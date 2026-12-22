import AppKit
import FetchlyCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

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
    @FocusState private var pageFocused: Bool
    @Environment(\.isWindowVisible) private var isWindowVisible
    /// The page's width, for how many tiles stand side by side.
    @State private var width: CGFloat = 0
    /// The waiting download being dragged to another place in the queue.
    @State private var dragged: Int64?

    private static let tileGap: CGFloat = 14
    private var columns: Int { max(1, Int((width + Self.tileGap) / (180 + Self.tileGap))) }
    /// Rows of tiles the full list offers before "Show all".
    private static let recentRows = 2

    var body: some View {
        page
            .background(Theme.window)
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
            .task(id: isShown && isWindowVisible) {
                guard isShown, isWindowVisible else { return }
                await viewModel.followSnapshots()
            }
            .onChange(of: navigation.selectedSection, initial: true) { _, new in
                if new.showsTransfers { section = new }
            }
            // A row chosen elsewhere, such as in Spotlight: shown whatever the
            // filters were. The full list has only the latest finished ones.
            .task(id: navigation.pendingTransferSelection) {
                guard let id = navigation.pendingTransferSelection else { return }
                navigation.pendingTransferSelection = nil
                viewModel.search = ""
                let finished = DownloadListStore.shared.all.first { $0.id == id }?.status == .completed
                navigation.selectedSection = .transfers(finished ? .finished : .all)
                selection = id
            }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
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
                policy.setSlowManual(!policy.slowManual)
            } label: {
                Label(t(policy.slowManual ? "menubar.slowOff" : "menubar.slowOn"), systemImage: policy.slowManual ? "tortoise.fill" : "tortoise")
                    .foregroundStyle(policy.slowManual ? AnyShapeStyle(Theme.warning) : AnyShapeStyle(.primary))
            }
            .help(t(policy.slowManual ? "menubar.slowOff" : "menubar.slowOn"))
        }
        // Keeps each group in a glass of its own on macOS 26.
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        ToolbarItemGroup(placement: .automatic) {
            Button {
                navigation.showCreateTorrent = true
            } label: {
                Label(t("menu.createTorrent"), systemImage: "doc.badge.plus")
            }
            .help(t("menu.createTorrent"))
            Button {
                showInspector.toggle()
            } label: {
                Label(t("inspector.toggle"), systemImage: "sidebar.trailing")
            }
            .help(t("inspector.toggle"))
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        // No room for the search on a narrow page: it goes above the list
        // there, as the toolbar would drop it without a trace.
        if !isNarrow {
            ToolbarItem(placement: .automatic) { searchField.frame(width: 180) }
        }
        addButton
    }

    private var isNarrow: Bool { width > 0 && width < 680 }

    private var searchField: some View {
        NativeSearchField(text: $viewModel.search, placeholder: t("library.searchPlaceholder"))
    }

    @ToolbarContentBuilder
    private var addButton: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        ToolbarItem(placement: isNarrow ? .automatic : .primaryAction) {
            Button {
                navigation.openAdd()
            } label: {
                MainButtonLabel(title: t("menu.addLink"), systemImage: "plus", iconOnly: isNarrow)
            }
            .mainButtonStyle()
            .help(t("nav.home"))
        }
    }

    /// What holds or slows the queue only matters where queued and running
    /// rows are shown.
    private var showsQueueHolds: Bool {
        [.transfers(.all), .transfers(.downloading), .transfers(.waiting)].contains(section)
    }

    /// What holds or slows the queue, so a waiting row doesn't look stuck.
    private func holdBanner(_ summary: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: policy.holds.isEmpty ? "tortoise" : "pause.circle")
                .foregroundStyle(Theme.warning)
            Text(summary).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
            Spacer()
            if policy.holds.isEmpty, policy.slowManual {
                Button(t("hold.slowOff")) { policy.setSlowManual(false) }
            }
            Button(t("hold.openSettings")) { navigation.selectedSection = .settings }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.warningSoft, in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - The page

    /// The groups on the page, and the places the arrow keys go through.
    private struct Shown {
        var groups: TransferGroups
        /// The finished ones with a tile, which may be fewer than there are.
        var tiles: [Download]
        /// The tiles are only today's, or the latest.
        var tilesTitle: String?
        var rows: [Download] { groups.running + groups.waiting + groups.seeding + groups.failed }
    }

    private var shown: Shown {
        let groups = viewModel.groups(for: section)
        // Only the full list without a search is an overview; everywhere
        // else every finished file is there.
        guard section == .transfers(.all), !isSearching, !groups.finished.isEmpty else {
            return Shown(groups: groups, tiles: groups.finished)
        }
        let today = groups.finished(on: .now)
        let latest = today.isEmpty ? groups.finished : today
        return Shown(
            groups: groups, tiles: Array(latest.prefix(columns * Self.recentRows)),
            tilesTitle: t(today.isEmpty ? "transfers.finishedLately" : "transfers.finishedToday")
        )
    }

    private var isSearching: Bool { !viewModel.search.trimmingCharacters(in: .whitespaces).isEmpty }

    private var page: some View {
        let shown = shown
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let errorMessage = viewModel.errorMessage {
                        Text(errorMessage).foregroundStyle(Theme.bad).font(.callout)
                    }
                    if showsQueueHolds, let summary = policy.summary { holdBanner(summary) }
                    // Only while the list is in front: it reads every second.
                    if isShown { SpeedHero() }
                    if isNarrow { searchField }
                    if shown.groups.isEmpty {
                        emptyState.frame(maxWidth: .infinity, minHeight: 240)
                    } else {
                        groups(shown)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .padding(.horizontal, 22)
                .padding(.top, 6)
                .padding(.bottom, 22)
                .background { Color.clear.contentShape(Rectangle()).onTapGesture { select(nil) } }
            }
            .staysBelowTitle()
            .focusable()
            .focusEffectDisabled()
            .focused($pageFocused)
            .onKeyPress(.upArrow) { move(.up, in: shown) }
            .onKeyPress(.downArrow) { move(.down, in: shown) }
            .onKeyPress(.leftArrow) { move(.left, in: shown) }
            .onKeyPress(.rightArrow) { move(.right, in: shown) }
            // Space previews the selected file, as in Finder, Return opens it.
            .onKeyPress(.space) {
                guard let url = selected?.finishedFile else { return .ignored }
                previewURL = previewURL == url ? nil : url
                return .handled
            }
            .onKeyPress(.return) {
                guard let url = selected?.finishedFile else { return .ignored }
                viewModel.open(url.path)
                return .handled
            }
            .onDeleteCommand {
                if let selected, !selected.status.isActive { pendingDelete = selected }
            }
            .onChange(of: selection) { _, id in
                // The rows' ids are optional, and so must this be to find one.
                if id != nil { proxy.scrollTo(id) }
            }
        }
    }

    @ViewBuilder
    private func groups(_ shown: Shown) -> some View {
        if !shown.groups.running.isEmpty {
            LazyVStack(spacing: 10) {
                ForEach(shown.groups.running) { download in
                    TransferCard(download: download, isSelected: isSelected(download), actions: actions(download))
                        .onTapGesture { select(download) }
                        .accessibilityAction { select(download) }
                        .id(download.id)
                }
            }
        }
        if !shown.groups.waiting.isEmpty { waitingLines(shown.groups.waiting) }
        if !shown.groups.seeding.isEmpty { lines(shown.groups.seeding) }
        if !shown.groups.failed.isEmpty {
            // The filter's own name says it everywhere else.
            if section != .transfers(.failed) { title(t("transfers.failed"), count: shown.groups.failed.count) }
            lines(shown.groups.failed)
        }
        if !shown.tiles.isEmpty {
            if let name = shown.tilesTitle {
                HStack {
                    title(name, count: shown.groups.finished(on: .now).count)
                    Spacer()
                    if shown.groups.finished.count > shown.tiles.count {
                        Button(t("transfers.showAll", ["count": "\(shown.groups.finished.count)"])) {
                            navigation.selectedSection = .transfers(.finished)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    }
                }
            }
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: Self.tileGap), count: columns), spacing: 16
            ) {
                ForEach(shown.tiles) { download in
                    FinishedTile(download: download, isSelected: isSelected(download), actions: actions(download))
                        .onTapGesture { select(download) }
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            if let url = download.finishedFile { viewModel.open(url.path) }
                        })
                        .id(download.id)
                }
            }
        }
    }

    private func title(_ name: String, count: Int) -> some View {
        HStack(spacing: 10) {
            Text(name).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Theme.text)
            if count > 0 { Text(verbatim: "\(count)").font(.system(size: 12.5)).foregroundStyle(Theme.tertiary) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// Rows on one line each, together in a card.
    private func lines(_ rows: [Download]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(rows) { download in
                line(download, isFirst: download.id == rows.first?.id)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .card()
    }

    /// The queue, in the order it starts them. Where all of it is shown, a
    /// row dragged onto another takes its place.
    private func waitingLines(_ rows: [Download]) -> some View {
        let canMove = !isSearching && [.transfers(.all), .transfers(.waiting)].contains(section)
        return LazyVStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, download in
                let row = line(download, startsAfter: index > 0 ? rows[index - 1] : nil, isFirst: index == 0)
                if canMove, let id = download.id {
                    row
                        .onDrag {
                            dragged = id
                            return QueueDrag.provider
                        }
                        .onDrop(of: [QueueDrag.type], delegate: QueueDrop(target: id, dragged: $dragged))
                        .accessibilityAction(named: t("queue.moveUp")) { viewModel.moveWaiting(id, by: -1) }
                        .accessibilityAction(named: t("queue.moveDown")) { viewModel.moveWaiting(id, by: 1) }
                } else {
                    row
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .card()
    }

    private func line(_ download: Download, startsAfter: Download? = nil, isFirst: Bool) -> some View {
        TransferLine(
            download: download, startsAfter: startsAfter, isSelected: isSelected(download), actions: actions(download)
        )
        .overlay(alignment: .top) {
            if !isFirst { Rectangle().fill(Theme.line).frame(height: 1) }
        }
        .onTapGesture { select(download) }
        .accessibilityAction { select(download) }
        .id(download.id)
    }

    private func actions(_ download: Download) -> TransferRowActions {
        TransferRowActions(quickLook: { previewURL = $0 }, askDelete: { pendingDelete = download })
    }

    // MARK: - Selection

    private func isSelected(_ download: Download) -> Bool { selection != nil && download.id == selection }

    private func select(_ download: Download?) {
        selection = download?.id
        pageFocused = true
    }

    /// An arrow key: the first one selects the first row.
    private func move(_ move: SelectionMove, in shown: Shown) -> KeyPress.Result {
        let ids = (shown.rows + shown.tiles).map(\.id)
        guard let index = ids.firstIndex(of: selection) else {
            guard let first = ids.first else { return .ignored }
            selection = first
            return .handled
        }
        if let next = move.from(index, list: shown.rows.count, grid: shown.tiles.count, columns: columns) {
            selection = ids[next]
        }
        return .handled
    }

    @ViewBuilder
    private var emptyState: some View {
        if isSearching {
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

/// A waiting download on its way to another place in the queue. The type is
/// the app's own, so nothing else takes the drop, least of all the window,
/// which opens the Add sheet for text.
private enum QueueDrag {
    static let type = UTType(exportedAs: "com.dangkhoabach.fetchly.queue-row")

    static var provider: NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { done in
            done(Data(), nil)
            return nil
        }
        return provider
    }
}

/// Moves the dragged row into the place of the one under the pointer, so the
/// others make room while it is still held.
private struct QueueDrop: DropDelegate {
    let target: Int64
    @Binding var dragged: Int64?

    func dropEntered(info: DropInfo) {
        guard let dragged, dragged != target else { return }
        TransfersViewModel.shared.moveWaiting(dragged, to: target)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragged = nil
        return true
    }
}
