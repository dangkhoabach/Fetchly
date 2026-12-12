import FetchlyCore
import Observation

/// Which downloads a transfer list shows, by where they are in their life.
/// Downloading counts the paused ones too: they started and go on from
/// where they stopped. Waiting is the queue's order, which can be changed.
enum TransferFilter: String, CaseIterable, Hashable {
    case all, downloading, waiting, seeding, finished, failed

    @MainActor
    var label: String { t("transfers.\(rawValue)") }

    var systemImage: String {
        switch self {
        case .all: "tray.full"
        case .downloading: "arrow.down.circle"
        case .waiting: "clock"
        case .seeding: "arrow.up.circle"
        case .finished: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        }
    }
}

enum SidebarSection: Hashable, Identifiable {
    case transfers(TransferFilter)
    case kind(FileCategory)
    case channels, feeds, recent, statistics, settings
    var id: Self { self }

    /// The sidebar's groups, by `t()` key, in order; Settings is pinned under them.
    static let groups: [(titleKey: String, sections: [SidebarSection])] = [
        ("nav.group.transfers", TransferFilter.allCases.map { .transfers($0) }),
        ("nav.group.kinds", FileCategory.allCases.map { .kind($0) }),
        ("nav.group.sources", [.channels, .feeds, .recent, .statistics]),
    ]

    /// Shown by the one transfer list, filtered.
    var showsTransfers: Bool {
        switch self {
        case .transfers, .kind: true
        default: false
        }
    }

    @MainActor
    var label: String {
        switch self {
        case .transfers(let filter): filter.label
        case .kind(let category): category.label
        case .channels: t("watch.kindChannels")
        case .feeds: t("watch.kindFeeds")
        case .recent: t("library.tabRecent")
        case .statistics: t("library.tabStatistics")
        case .settings: t("nav.settings")
        }
    }

    var systemImage: String {
        switch self {
        case .transfers(let filter): filter.systemImage
        case .kind(let category): category.systemImage
        case .channels: "play.rectangle.on.rectangle"
        case .feeds: "dot.radiowaves.up.forward"
        case .recent: "clock.arrow.circlepath"
        case .statistics: "chart.bar"
        case .settings: "gearshape"
        }
    }
}

/// The Add sheet's tabs: one link, several links, or the files of a site.
enum AddTab: Hashable {
    case link, batch, site
}

/// Cross-section navigation, shared across the sidebar's destinations —
/// mirrors `home-state.tsx`'s `pendingFetchUrl` ("Recent links" → fetch
/// again in the Add sheet) plus the section switch itself, which react-router
/// handled implicitly via routes.
@Observable
@MainActor
final class AppNavigationState {
    static let shared = AppNavigationState()

    var selectedSection: SidebarSection = .transfers(.all)
    /// The Add sheet over the window, and the tab it shows.
    var showAddDownload = false
    var addTab = AddTab.link

    /// Opens the Add sheet on a tab and brings the window forward.
    func openAdd(_ tab: AddTab = .link) {
        addTab = tab
        showAddDownload = true
        WindowPresenter.showMainWindow()
    }

    /// Closes the Add sheet on the list, where what it started shows.
    func showDownloads() {
        showAddDownload = false
        selectedSection = .transfers(.all)
    }

    /// Set by another section (e.g. "Recent links") to ask the Add sheet to
    /// fetch a URL as soon as it's open. The sheet clears it once handled.
    var pendingFetchUrl: String?
    /// The page the pending link came from, when the sender said.
    var pendingReferrer: String?
    /// Several links from outside the app, for the Add sheet's batch box.
    var pendingBatchText: String?
    /// Bumped to put the cursor in the Add sheet's link field (⌘N).
    var linkFieldFocusTick = 0
    /// The Create Torrent sheet, shown over the list.
    var showCreateTorrent = false
    /// A row for the transfer list to select, such as one chosen in Spotlight.
    var pendingTransferSelection: Int64?

    private init() {}
}
