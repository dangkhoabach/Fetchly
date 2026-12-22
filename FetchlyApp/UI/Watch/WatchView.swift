import FetchlyCore
import SwiftUI

/// Channels and playlists whose new videos download.
struct ChannelsWatchView: View {
    @State private var viewModel = WatchViewModel()
    @State private var pendingRemoveChannel: WatchedChannel?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                TextField(t("watch.urlPlaceholder"), text: $viewModel.url)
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

            if viewModel.channels.isEmpty {
                Text(t("watch.empty")).foregroundStyle(Theme.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(viewModel.channels) { channel in
                    row(channel)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                // A row added at the top otherwise keeps the one-line height
                // the list guessed for it, cutting off its second line.
                .environment(\.defaultMinListRowHeight, 50)
            }
        }
        .task { viewModel.refresh() }
        .confirmationDialog(
            t("watch.removeConfirmTitle"),
            isPresented: Binding(
                get: { pendingRemoveChannel != nil },
                set: { if !$0 { pendingRemoveChannel = nil } }
            )
        ) {
            Button(t("watch.remove"), role: .destructive) {
                if let channel = pendingRemoveChannel {
                    viewModel.remove(channel.id ?? -1)
                }
                pendingRemoveChannel = nil
            }
        }
    }

    private func row(_ channel: WatchedChannel) -> some View {
        HStack(spacing: 12) {
            IconTile(systemImage: "play.rectangle", size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Text(
                    channel.lastCheckedAt.map { t("watch.lastChecked", ["time": $0.shown(date: .abbreviated, time: .shortened)]) }
                        ?? t("watch.neverChecked")
                )
                .font(.caption).foregroundStyle(Theme.tertiary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { channel.enabled },
                set: { viewModel.toggle(channel.id ?? -1, enabled: $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .accessibilityLabel(t("watch.enabledToggle"))
            IconButton(t("watch.remove"), "trash") { pendingRemoveChannel = channel }
        }
        .padding(.vertical, 6)
    }
}
