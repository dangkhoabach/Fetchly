import AppKit
import FetchlyCore
import QuickLook
import SwiftUI

/// Every download in one list, running or finished, narrowed by what the
/// sidebar picks: a state or a kind of file.
struct TransfersView: View {
    @Bindable private var viewModel = TransfersViewModel.shared
    @Bindable private var navigation = AppNavigationState.shared
    private var policy: QueuePolicyController { QueuePolicyController.shared }
    /// The last list the sidebar picked, kept while another section is in front.
    @State private var section = SidebarSection.transfers(.all)
    @State private var selection: Int64?
    @State private var showInspector = false
    @State private var previewURL: URL?
    @State private var pendingDelete: Download?

    private var isShown: Bool { navigation.selectedSection.showsTransfers }
    private var selected: Download? { DownloadListStore.shared.all.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 0) {
            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.callout).padding(10)
                Divider()
            }
            if showsQueueHolds, let summary = policy.summary {
                holdBanner(summary)
                Divider()
            }
            list
            // Only while the list is in front: it reads every second.
            if isShown { TransferStatusBar() }
        }
        // What ⌘. acts on, only while the list is on screen: every section
        // stays mounted.
        .focusedSceneValue(\.selectedDownload, isShown ? selected : nil)
        .sheet(isPresented: $navigation.showCreateTorrent) { CreateTorrentView() }
        .inspector(isPresented: $showInspector) {
            DownloadInspector(download: selected)
        }
        .quickLookPreview($previewURL)
        .toolbar { if isShown { toolbarItems } }
        .confirmationDialog(
            t("library.deleteDownloadConfirmTitle"),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            Button(t("library.delete"), role: .destructive) {
                if let id = pendingDelete?.id { viewModel.delete(id, deleteFile: false) }
                pendingDelete = nil
            }
        }
        .task { viewModel.start() }
        .task(id: isShown) {
            guard isShown else { return }
            await viewModel.followSnapshots()
        }
        .onChange(of: navigation.selectedSection, initial: true) { _, new in
            if new.showsTransfers { section = new }
        }
        // A row chosen elsewhere, such as in Spotlight: shown whatever the
        // filters were.
        .task(id: navigation.pendingTransferSelection) {
            guard let id = navigation.pendingTransferSelection else { return }
            navigation.pendingTransferSelection = nil
            viewModel.search = ""
            navigation.selectedSection = .transfers(.all)
            selection = id
        }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            Button {
                navigation.openAdd()
            } label: {
                Label(t("nav.home"), systemImage: "plus")
            }
            .help(t("nav.home"))
            Button {
                Task { await viewModel.pauseAll() }
            } label: {
                Label(t("queue.pauseAll"), systemImage: "pause")
            }
            .help(t("queue.pauseAll"))
            .disabled(!DownloadListStore.shared.all.contains { $0.status == .downloading || $0.status == .queued })
            Button {
                Task { await viewModel.resumeAll() }
            } label: {
                Label(t("queue.resumeAll"), systemImage: "play")
            }
            .help(t("queue.resumeAll"))
            .disabled(!DownloadListStore.shared.all.contains { $0.status == .paused })
            Button {
                navigation.showCreateTorrent = true
            } label: {
                Label(t("menu.createTorrent"), systemImage: "doc.badge.plus")
            }
            .help(t("menu.createTorrent"))
        }
        // Keeps the search field out of the buttons' shared glass on macOS 26.
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        ToolbarItemGroup(placement: .automatic) {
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

    /// What holds or slows the queue only matters where queued and running
    /// rows are shown.
    private var showsQueueHolds: Bool {
        [.transfers(.all), .transfers(.downloading), .transfers(.waiting)].contains(section)
    }

    /// What holds or slows the queue, so a waiting row doesn't look stuck.
    private func holdBanner(_ summary: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: policy.holds.isEmpty ? "tortoise" : "pause.circle")
                .foregroundStyle(.orange)
            Text(summary).font(.callout)
            Spacer()
            if policy.holds.isEmpty, policy.slowManual {
                Button(t("hold.slowOff")) { policy.setSlowManual(false) }
            }
            Button(t("hold.openSettings")) { navigation.selectedSection = .settings }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.1))
    }

    @ViewBuilder
    private var list: some View {
        let rows = viewModel.rows(for: section)
        if rows.isEmpty {
            // Takes the height the list would, so the status bar stays at the bottom.
            emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // A real `List` so rows get the system's selection, hover and
            // separators, and the Liquid Glass material on macOS 26.
            List(selection: $selection) {
                if section == .transfers(.waiting), viewModel.search.isEmpty {
                    // Only the waiting ones can be reordered: the order is
                    // which starts next.
                    ForEach(rows, id: \.listKey) { row($0) }
                        .onMove { viewModel.moveWaiting(from: $0, to: $1) }
                } else {
                    ForEach(rows, id: \.listKey) { download in
                        row(download).onDrag { dragItem(download) }
                    }
                }
            }
            .listStyle(.inset)
            // A row the list adds without measuring it otherwise keeps the
            // one-line height it guessed, cutting off everything under the name.
            .environment(\.defaultMinListRowHeight, 55)
            // Space previews the selected file, as in Finder.
            .onKeyPress(.space) {
                guard let url = selected?.finishedFile else { return .ignored }
                previewURL = previewURL == url ? nil : url
                return .handled
            }
            .onDeleteCommand {
                if let selected, !selected.status.isActive { pendingDelete = selected }
            }
        }
    }

    private func row(_ download: Download) -> some View {
        TransferRow(download: download, quickLook: { previewURL = $0 }, askDelete: { pendingDelete = download })
            .tag(download.id ?? -1)
    }

    /// The file itself, for Finder and other apps; nothing for a row with no
    /// file yet or whose file is gone.
    private func dragItem(_ download: Download) -> NSItemProvider {
        download.finishedFile.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider()
    }

    @ViewBuilder
    private var emptyState: some View {
        if !viewModel.search.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView(t("library.noMatches"), systemImage: "magnifyingglass")
        } else {
            switch section {
            case .transfers(let filter):
                ContentUnavailableView {
                    Label(t("transfers.empty.\(filter.rawValue)"), systemImage: filter.systemImage)
                } description: {
                    if filter == .all { Text(t("transfers.emptyHint")) }
                }
            case .kind(let category):
                ContentUnavailableView(
                    t("transfers.emptyKind", ["kind": category.label]), systemImage: category.systemImage
                )
            default:
                EmptyView()
            }
        }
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
