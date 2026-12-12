import FetchlyCore
import Observation

/// Backs the menu bar icon and panel: the downloads in progress, read from
/// `DownloadListStore`, which follows the database as it changes.
@Observable
@MainActor
public final class MenuBarStatsViewModel {
    public static let shared = MenuBarStatsViewModel()

    private init() {}

    public var activeDownloadCount: Int { DownloadListStore.shared.transferring.count }
    /// Downloading first, then waiting for a slot, then paused.
    public var activeDownloads: [Download] { Self.active(in: DownloadListStore.shared.all) }

    public func start() {
        DownloadListStore.shared.start()
    }

    /// What the menu bar panel lists: downloading, then queued, then paused,
    /// each in queue order.
    nonisolated static func active(in downloads: [Download]) -> [Download] {
        let ordered = TransfersViewModel.ordered(downloads.filter(\.status.isActive))
        return ordered.filter { $0.status == .downloading || $0.status == .finishing }
            + ordered.filter { $0.status == .queued }
            + ordered.filter { $0.status == .paused }
    }
}
