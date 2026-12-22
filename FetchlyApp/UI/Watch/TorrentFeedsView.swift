import FetchlyCore
import SwiftUI

/// RSS and Atom feeds whose new torrents download by themselves.
struct TorrentFeedsView: View {
    @State private var viewModel = TorrentFeedsViewModel()
    @State private var editing: TorrentFeed?
    @State private var pendingRemove: TorrentFeed?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                TextField(t("feeds.urlPlaceholder"), text: $viewModel.url)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .onSubmit { Task { await viewModel.add() } }
                Button {
                    Task { await viewModel.add() }
                } label: {
                    if viewModel.adding {
                        ProgressView().controlSize(.small)
                    } else {
                        MainButtonLabel(title: t("watch.add"))
                    }
                }
                .mainButtonStyle()
                .controlSize(.large)
                .disabled(viewModel.adding || viewModel.url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding()

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage).foregroundStyle(Theme.bad).font(.callout).padding(.horizontal)
            }

            if viewModel.feeds.isEmpty {
                Text(t("feeds.empty"))
                    .foregroundStyle(Theme.tertiary)
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(viewModel.feeds, id: \.listKey) { feed in
                    row(feed)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                // A row added at the top otherwise keeps the one-line height
                // the list guessed for it, cutting off its second line.
                .environment(\.defaultMinListRowHeight, 50)
            }
        }
        .task { viewModel.refresh() }
        .sheet(item: $editing) { feed in
            TorrentFeedEditor(feed: feed) { viewModel.save($0) }
        }
        .confirmationDialog(
            t("feeds.removeConfirmTitle"),
            isPresented: Binding(get: { pendingRemove != nil }, set: { if !$0 { pendingRemove = nil } })
        ) {
            Button(t("watch.remove"), role: .destructive) {
                if let id = pendingRemove?.id { viewModel.remove(id) }
                pendingRemove = nil
            }
        }
    }

    private func row(_ feed: TorrentFeed) -> some View {
        HStack(spacing: 12) {
            IconTile(systemImage: "dot.radiowaves.up.forward", size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(feed.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Text(verbatim: feed.url).font(.caption).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.middle)
                if let error = feed.lastError.map(failureText) {
                    // One line, the rest on hover: the list doesn't grow a row it shows.
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(Theme.warning).lineLimit(1).help(error)
                } else {
                    Text(
                        feed.lastCheckedAt.map {
                            t("watch.lastChecked", ["time": $0.shown(date: .abbreviated, time: .shortened)])
                        } ?? t("watch.neverChecked")
                    )
                    .font(.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
                }
                if let words = wordsSummary(feed) {
                    Text(words).font(.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
                }
            }
            Spacer()
            if let id = feed.id, viewModel.checking.contains(id) {
                ProgressView().controlSize(.small)
            } else {
                IconButton(t("feeds.checkNow"), "arrow.clockwise") { Task { await viewModel.checkNow(feed.id ?? -1) } }
            }
            IconButton(t("feeds.edit"), "slider.horizontal.3") { editing = feed }
            Toggle("", isOn: Binding(
                get: { feed.enabled },
                set: { viewModel.toggle(feed.id ?? -1, enabled: $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .accessibilityLabel(t("watch.enabledToggle"))
            IconButton(t("watch.remove"), "trash") { pendingRemove = feed }
        }
        .padding(.vertical, 6)
    }

    private func wordsSummary(_ feed: TorrentFeed) -> String? {
        var parts: [String] = []
        if !feed.mustContain.isEmpty { parts.append(t("feeds.summaryContains", ["words": feed.mustContain])) }
        if !feed.mustNotContain.isEmpty { parts.append(t("feeds.summaryExcludes", ["words": feed.mustNotContain])) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A feed's name, words, interval and folder.
private struct TorrentFeedEditor: View {
    @State var feed: TorrentFeed
    let onSave: (TorrentFeed) -> Void
    @Environment(\.dismiss) private var dismiss

    private static let intervals = [15, 30, 60, 180, 360, 1440]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("feeds.edit")).font(.headline)
            Form {
                TextField(t("feeds.name"), text: $feed.title)
                TextField(t("feeds.mustContain"), text: $feed.mustContain, prompt: Text(t("feeds.wordsPrompt")))
                TextField(t("feeds.mustNotContain"), text: $feed.mustNotContain, prompt: Text(t("feeds.wordsPrompt")))
                Picker(t("feeds.interval"), selection: $feed.intervalMinutes) {
                    ForEach(Self.intervals, id: \.self) { minutes in
                        Text(intervalLabel(minutes)).tag(minutes)
                    }
                }
                LabeledContent(t("settings.torrents.folder")) {
                    HStack {
                        Text(verbatim: feed.outputDir).lineLimit(1).truncationMode(.middle)
                        Button(t("feeds.chooseFolder")) {
                            if let picked = OutputDirWarningView.pickOutputDir(current: feed.outputDir) { feed.outputDir = picked }
                        }
                    }
                }
            }
            Text(t("feeds.wordsHelp")).font(.caption).foregroundStyle(Theme.tertiary)
            HStack {
                Spacer()
                Button(t("settings.cancel")) { dismiss() }
                    .quietButtonStyle()
                    .keyboardShortcut(.cancelAction)
                Button {
                    feed.title = feed.title.trimmingCharacters(in: .whitespaces)
                    if feed.title.isEmpty { feed.title = feed.url }
                    onSave(feed)
                    dismiss()
                } label: { MainButtonLabel(title: t("settings.save")) }
                .mainButtonStyle()
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(Theme.window)
    }

    private func intervalLabel(_ minutes: Int) -> String {
        minutes < 60 ? t("feeds.everyMinutes", ["count": "\(minutes)"]) : t("feeds.everyHours", ["count": "\(minutes / 60)"])
    }
}

private extension TorrentFeed {
    /// The row's identity in the list: its id and whether it shows the words
    /// line. In a split view the list measures a row it adds once and keeps
    /// that height, so a feed that gains or loses that line is a new row there.
    var listKey: String {
        "\(id ?? -1)-\(mustContain.isEmpty && mustNotContain.isEmpty ? "plain" : "words")"
    }
}
