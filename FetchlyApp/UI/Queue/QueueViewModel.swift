import FetchlyCore
import Observation

/// Ports `pages/Queue.tsx`'s logic — polls the DB for the "downloading" list
/// (same interval-loop shape as `MenuBarStatsViewModel`/`ChannelWatcher`)
/// instead of listening for a `download-complete`/`download-error` Tauri
/// event, since there's no cross-process boundary to bridge anymore; live
/// per-download progress comes from `DownloadEventCenter` instead, the
/// single subscriber of `DownloadManager`'s event stream.
@Observable
@MainActor
final class QueueViewModel {
    private(set) var downloads: [Download] = []
    private var pollTask: Task<Void, Never>?

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Every row the queue still owns: running, paused and waiting. Running
    /// and paused ones come first, then the waiting ones, each group in queue
    /// order, so the list reads top-down as "started, then waiting".
    func refresh() {
        guard let all = try? AppServices.downloadRepo.list() else { return }
        downloads = Self.ordered(all.filter(\.status.isActive))
    }

    nonisolated static func ordered(_ active: [Download]) -> [Download] {
        active.sorted { lhs, rhs in
            if (lhs.status == .queued) != (rhs.status == .queued) {
                return rhs.status == .queued
            }
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.position != rhs.position { return lhs.position < rhs.position }
            return (lhs.id ?? 0) < (rhs.id ?? 0)
        }
    }

    /// The status comes from the database, so a download paused before the
    /// app last quit shows as paused too.
    func togglePause(_ download: Download) async {
        guard let id = download.id else { return }
        if download.status == .paused {
            await AppServices.downloadManager.resume(downloadId: id)
        } else {
            await AppServices.downloadManager.pause(downloadId: id)
        }
        refresh()
    }

    func cancel(_ id: Int64) async {
        await AppServices.downloadManager.cancel(downloadId: id)
        refresh()
    }
}
