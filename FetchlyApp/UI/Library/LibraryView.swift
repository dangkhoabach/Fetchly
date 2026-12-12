import AppKit
import FetchlyCore
import QuickLook
import SwiftUI

@MainActor
private func statusLabel(_ status: DownloadStatus) -> String {
    switch status {
    // Queued rows are filtered out of this list (they live in Queue until
    // they start), but the switch still has to cover the case.
    case .queued: return t("queue.waiting")
    case .paused: return t("queue.paused")
    case .downloading, .finishing: return t("library.status.downloading")
    case .completed: return t("library.status.completed")
    case .error: return t("library.status.error")
    case .canceled: return t("library.status.canceled")
    }
}

private func statusColor(_ status: DownloadStatus) -> Color {
    switch status {
    case .queued, .paused: return .secondary
    case .downloading, .finishing: return .secondary
    case .completed: return .green
    case .error: return .red
    case .canceled: return .secondary
    }
}

struct LibraryView: View {
    @State private var viewModel = LibraryViewModel()
    @Bindable private var navigation = AppNavigationState.shared
    @State private var pendingDeleteDownload: Download?
    @State private var pendingDeleteRecent: UrlHistoryEntry?
    @State private var showClearRecentConfirm = false
    @State private var selection: Int64?
    @State private var showInspector = false
    @State private var previewURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.callout).padding([.horizontal, .top])
            }

            switch viewModel.tab {
            case .downloads: downloadsTab
            case .recent: recentTab
            case .statistics: StatisticsView()
            }
        }
        .task { viewModel.start() }
        // A row chosen elsewhere, such as in Spotlight: shown whatever the
        // filters were.
        .task(id: navigation.pendingLibrarySelection) {
            guard let id = navigation.pendingLibrarySelection else { return }
            navigation.pendingLibrarySelection = nil
            viewModel.tab = .downloads
            viewModel.search = ""
            viewModel.categoryFilter = nil
            viewModel.statusFilter = .all
            selection = id
        }
        .inspector(isPresented: Binding(get: { showInspector && viewModel.tab == .downloads }, set: { showInspector = $0 })) {
            DownloadInspector(download: viewModel.records.first { $0.id == selection })
        }
        .quickLookPreview($previewURL)
        // A real `.toolbar` (merges into the window's title bar chrome and
        // picks up the Liquid Glass toolbar material on macOS 26+ for free)
        // instead of a Picker floating in the content area.
        //
        // `.toolbar` content is collected from every view in the tree via a
        // preference key, not gated by that view's own visibility/opacity —
        // now that ContentView keeps all four tabs mounted at once (so their
        // state survives a sidebar switch), this view's toolbar would keep
        // contributing even while another tab is on screen unless it's
        // explicitly guarded by whether Library is the active tab.
        .toolbar {
            if navigation.selectedSection == .library {
                ToolbarItemGroup(placement: .automatic) {
                    Picker(t("nav.library"), selection: $viewModel.tab) {
                        Text(t("library.tabDownloads")).tag(LibraryViewModel.Tab.downloads)
                        Text(t("library.tabRecent")).tag(LibraryViewModel.Tab.recent)
                        Text(t("library.tabStatistics")).tag(LibraryViewModel.Tab.statistics)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                // Without this, macOS 26's Liquid Glass toolbar fuses the
                // segmented Picker above with the search field/Clear button
                // below into one shared glass container even though they're
                // separate `ToolbarItemGroup`s — the same merging SignalBar
                // documented and worked around with this exact API.
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .automatic)
                }

                if viewModel.tab == .downloads {
                    ToolbarItemGroup(placement: .automatic) {
                        Picker(t("library.filterCategory"), selection: $viewModel.categoryFilter) {
                            Text(t("library.filterAllCategories")).tag(FileCategory?.none)
                            Divider()
                            ForEach(FileCategory.allCases, id: \.self) { category in
                                Label(category.label, systemImage: category.systemImage).tag(FileCategory?.some(category))
                            }
                        }
                        Picker(t("library.filterStatus"), selection: $viewModel.statusFilter) {
                            Text(t("library.filterAllStatuses")).tag(LibraryViewModel.StatusFilter.all)
                            Text(t("library.status.completed")).tag(LibraryViewModel.StatusFilter.completed)
                            Text(t("library.filterFailed")).tag(LibraryViewModel.StatusFilter.failed)
                        }
                        NativeSearchField(text: $viewModel.search, placeholder: t("library.searchPlaceholder"))
                            .frame(width: 200)
                        Button {
                            showInspector.toggle()
                        } label: {
                            Label(t("inspector.toggle"), systemImage: "sidebar.trailing")
                        }
                        .help(t("inspector.toggle"))
                    }
                }

                if viewModel.tab == .recent {
                    ToolbarItemGroup(placement: .automatic) {
                        NativeSearchField(text: $viewModel.recentSearch, placeholder: t("library.recentSearchPlaceholder"))
                            .frame(width: 200)
                        if !viewModel.recentLinks.isEmpty {
                            // Still a plain, unstyled `Button` — its native pill
                            // chrome comes from the system, not from us — just
                            // padding the label text itself so a short word like
                            // "Clear all" isn't cramped against the pill's edges.
                            Button { showClearRecentConfirm = true } label: {
                                Text(t("library.recentClear")).padding(.horizontal, 4)
                            }
                        }
                    }
                }
            }
        }
        .confirmationDialog(
            t("library.deleteDownloadConfirmTitle"),
            isPresented: Binding(
                get: { pendingDeleteDownload != nil },
                set: { if !$0 { pendingDeleteDownload = nil } }
            )
        ) {
            Button(t("library.delete"), role: .destructive) {
                if let record = pendingDeleteDownload {
                    viewModel.delete(record.id ?? -1, deleteFile: false)
                }
                pendingDeleteDownload = nil
            }
        }
        .confirmationDialog(
            t("library.deleteRecentConfirmTitle"),
            isPresented: Binding(
                get: { pendingDeleteRecent != nil },
                set: { if !$0 { pendingDeleteRecent = nil } }
            )
        ) {
            Button(t("library.delete"), role: .destructive) {
                if let entry = pendingDeleteRecent {
                    viewModel.deleteRecent(entry.id ?? -1)
                }
                pendingDeleteRecent = nil
            }
        }
        .confirmationDialog(
            t("library.recentClearConfirmTitle"),
            isPresented: $showClearRecentConfirm
        ) {
            Button(t("library.recentClear"), role: .destructive) { viewModel.clearRecent() }
        }
    }

    @ViewBuilder
    private var downloadsTab: some View {
        if viewModel.records.isEmpty {
            Text(t("library.empty")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.filteredRecords.isEmpty {
            Text(t("library.noMatches")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $selection) {
                ForEach(viewModel.filteredRecords) { record in
                    downloadRow(record)
                        .tag(record.id ?? -1)
                        .contextMenu {
                            if let url = fileURL(record) {
                                Button(t("library.quickLook")) { previewURL = url }
                                Divider()
                            }
                            TorrentMenuItems(download: record)
                            CategoryMenu(record: record) { viewModel.setCategory(record.id, $0) }
                        }
                        .onDrag { dragItem(record) }
                }
            }
            .listStyle(.inset)
            // Space previews the selected file, as in Finder.
            .onKeyPress(.space) {
                guard let url = fileURL(viewModel.records.first { $0.id == selection }) else { return .ignored }
                previewURL = previewURL == url ? nil : url
                return .handled
            }
        }
    }

    /// The finished file, when it is still where it was saved.
    private func fileURL(_ record: Download?) -> URL? {
        guard let record, record.status == .completed, let path = record.outputPath,
              FileManager.default.fileExists(atPath: path)
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// The file itself, for Finder and other apps; nothing for a row whose
    /// file is gone.
    private func dragItem(_ record: Download) -> NSItemProvider {
        fileURL(record).flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider()
    }

    private func downloadRow(_ record: Download) -> some View {
        HStack(spacing: 10) {
            Image(systemName: OrganizationStore.shared.rules.category(of: record).systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title).font(.callout).lineLimit(1)
                Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
                if record.status == .error, let message = record.errorMessage {
                    // Core writes a language-neutral marker for the
                    // "interrupted by a crash/quit" case; everything else is
                    // yt-dlp's own stderr, which has no translation to give.
                    let shown = message == DownloadRepository.interruptedErrorMessage ? t("library.status.interruptedHint") : message
                    // One line keeps the row compact; the full reason (a
                    // filesystem error can run long) is a hover away.
                    Text(shown).font(.caption).foregroundStyle(.red).lineLimit(1).help(shown)
                }
            }
            Spacer()
            Text(statusLabel(record.status))
                .font(.caption.bold())
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(statusColor(record.status).opacity(0.15), in: Capsule())
                .foregroundStyle(statusColor(record.status))

            if record.status == .completed, let path = record.outputPath {
                Button { viewModel.open(path) } label: { Image(systemName: "play.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t("library.play"))
                Button { viewModel.reveal(path) } label: { Image(systemName: "folder") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t("library.reveal"))
            }
            // Everything a retry needs (url, format, folder) is already on the
            // row, so a failed or cancelled download doesn't have to be set up
            // again by hand.
            if record.status == .error || record.status == .canceled {
                Button { viewModel.retry(record) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t("library.retry"))
            }
            Button { pendingDeleteDownload = record } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(t("library.delete"))
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var recentTab: some View {
        if viewModel.filteredRecent.isEmpty {
            Text(t("library.recentEmpty")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(viewModel.filteredRecent) { entry in
                recentRow(entry)
            }
            .listStyle(.inset)
        }
    }

    private func recentRow(_ entry: UrlHistoryEntry) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(.callout).lineLimit(1)
                Text(
                    entry.lastFetchedAt.formatted(date: .abbreviated, time: .shortened)
                        + (entry.fetchCount > 1 ? " · " + t("library.recentFetchCount", ["count": "\(entry.fetchCount)"]) : "")
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { viewModel.refetch(entry.url) } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain)
                .accessibilityLabel(t("library.refetch"))
            Button { pendingDeleteRecent = entry } label: { Image(systemName: "trash") }
                .buttonStyle(.plain)
                .accessibilityLabel(t("library.delete"))
        }
        .padding(.vertical, 6)
    }
}

/// "Category" in a row's context menu: the automatic choice or one of them.
struct CategoryMenu: View {
    let record: Download
    let choose: (FileCategory?) -> Void

    var body: some View {
        Menu(t("library.category")) {
            let automatic = OrganizationStore.shared.rules.category(of: { var row = record; row.category = nil; return row }())
            Button {
                choose(nil)
            } label: {
                checked(record.category == nil, t("library.categoryAutomatic", ["category": automatic.label]))
            }
            Divider()
            ForEach(FileCategory.allCases, id: \.self) { category in
                Button {
                    choose(category)
                } label: {
                    checked(record.category == category, category.label)
                }
            }
        }
    }

    @ViewBuilder
    private func checked(_ on: Bool, _ title: String) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }
}
