import AppKit
import FetchlyCore
import Foundation
import Observation

/// The one list of downloads, whatever their state, filtered from the
/// sidebar. The rows come from `DownloadListStore`, which follows the
/// database; the live figures of each running download (bytes, speed,
/// connections) are asked of `DownloadManager` four times a second while the
/// list is shown. Shared, so the sidebar can count what each filter holds.
@Observable
@MainActor
final class TransfersViewModel {
    static let shared = TransfersViewModel()

    private(set) var snapshots: [Int64: TransferSnapshot] = [:]
    /// Torrents downloading or seeding, with peers and upload speed.
    private(set) var torrents: [Int64: TorrentStatus] = [:]
    private(set) var seedingIds: Set<Int64> = []
    /// The pieces each downloading torrent has, for its bar; read once a
    /// second, as the map changes slowly and is the largest answer.
    private(set) var pieces: [Int64: [Bool]] = [:]
    /// Matches the title, the link or the file's name.
    var search = ""
    var errorMessage: String?

    private init() {}

    func start() {
        DownloadListStore.shared.start()
    }

    /// Started ones first, then the waiting ones in queue order, then
    /// everything else newest first, as the database gives it.
    private var everything: [Download] {
        let all = DownloadListStore.shared.all
        return Self.ordered(all.filter(\.status.isActive)) + all.filter { !$0.status.isActive }
    }

    /// The queue, in the order it starts them; the only rows that can be
    /// dragged into another order.
    var waiting: [Download] { Self.ordered(DownloadListStore.shared.active).filter { $0.status == .queued } }

    func isSeeding(_ download: Download) -> Bool {
        download.id.map(seedingIds.contains) ?? false
    }

    func rows(for section: SidebarSection) -> [Download] {
        let rows: [Download]
        switch section {
        case .transfers(let filter): rows = everything.filter { matches($0, filter) }
        case .kind(let category):
            let rules = OrganizationStore.shared.rules
            rows = everything.filter { rules.category(of: $0) == category }
        default: rows = []
        }
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return rows }
        return rows.filter { [$0.title, $0.url, $0.outputPath ?? ""].contains { $0.lowercased().contains(query) } }
    }

    func count(_ filter: TransferFilter) -> Int {
        DownloadListStore.shared.all.count { matches($0, filter) }
    }

    private func matches(_ download: Download, _ filter: TransferFilter) -> Bool {
        switch filter {
        case .all: true
        case .downloading: [.downloading, .finishing, .paused].contains(download.status)
        case .waiting: download.status == .queued
        case .seeding: isSeeding(download)
        case .finished: download.status == .completed
        case .failed: download.status == .error || download.status == .canceled
        }
    }

    /// Runs while the list is on screen.
    func followSnapshots() async {
        var tick = 0
        while !Task.isCancelled {
            if tick % 4 == 0 {
                var freshPieces: [Int64: [Bool]] = [:]
                for download in DownloadListStore.shared.transferring where download.kind == .torrent {
                    guard let id = download.id else { continue }
                    freshPieces[id] = await AppServices.downloadManager.torrentPieces(downloadId: id)
                }
                if freshPieces != pieces { pieces = freshPieces }
            }
            tick += 1
            var fresh: [Int64: TransferSnapshot] = [:]
            var freshTorrents = await AppServices.downloadManager.seedingTorrents()
            let freshSeeding = Set(freshTorrents.keys)
            for download in DownloadListStore.shared.transferring {
                guard let id = download.id else { continue }
                fresh[id] = await AppServices.downloadManager.snapshot(downloadId: id)
                if download.kind == .torrent {
                    freshTorrents[id] = await AppServices.downloadManager.torrentStatus(downloadId: id)
                }
            }
            if fresh != snapshots { snapshots = fresh }
            if freshTorrents != torrents { torrents = freshTorrents }
            if freshSeeding != seedingIds { seedingIds = freshSeeding }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Running and paused ones come first, then the waiting ones, each group
    /// in queue order, so the list reads top-down as "started, then waiting".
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
    /// Also what Downloads › Pause or Resume (⌘.) does to the selected row.
    static func togglePause(_ download: Download) async {
        guard let id = download.id else { return }
        if download.status == .paused {
            await AppServices.downloadManager.resume(downloadId: id)
        } else {
            await AppServices.downloadManager.pause(downloadId: id)
        }
    }

    func startNow(_ id: Int64) async {
        await AppServices.downloadManager.startNow(downloadId: id)
    }

    func cancel(_ id: Int64) async {
        await AppServices.downloadManager.cancel(downloadId: id)
    }

    func stopSeeding(_ id: Int64) async {
        await AppServices.downloadManager.stopSeeding(downloadId: id)
        seedingIds.remove(id)
    }

    func pauseAll() async {
        await AppServices.downloadManager.pauseAll()
    }

    func resumeAll() async {
        await AppServices.downloadManager.resumeAll()
    }

    /// Drag and drop among the waiting downloads.
    func moveWaiting(from source: IndexSet, to destination: Int) {
        var ids = waiting.compactMap(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        try? AppServices.downloadRepo.setOrder(ids)
    }

    /// Nil goes back to the category the file itself suggests.
    func setCategory(_ id: Int64?, _ category: FileCategory?) {
        guard let id else { return }
        try? AppServices.downloadRepo.setCategory(id: id, category)
    }

    /// A failed file download keeps its part file for Retry; deleting the
    /// row removes that too, whatever `deleteFile` says.
    func delete(_ id: Int64, deleteFile: Bool) {
        Task {
            await AppServices.downloadManager.discardData(downloadId: id)
            do {
                if deleteFile, let path = try AppServices.downloadRepo.outputPath(id: id) {
                    try? FileManager.default.removeItem(atPath: path)
                }
                try AppServices.downloadRepo.delete(id: id)
            } catch {
                errorMessage = "\(t("library.deleteError")): \(error)"
            }
        }
    }

    /// Re-runs a download that failed or was cancelled. A row that kept its
    /// request goes back in the queue as it was, and a file download goes on
    /// from its part file. An older row is started again as a new download,
    /// reusing the url, format selector and output folder already on it.
    ///
    /// For those older rows the rest of the options (output format, metadata
    /// embedding, cookies) aren't stored per download, so this takes them from the current
    /// settings. That only differs from the original run if those settings
    /// changed since — with one narrow exception worth knowing about: an
    /// audio-only download retried this way doesn't get the remux-for-
    /// thumbnail-embedding treatment, because `audio_only` isn't recorded
    /// either. Storing it would need a schema change for a case this small.
    /// Chapter splitting is skipped here for the same reason — it's a
    /// per-download choice made in the Add sheet, not a stored setting.
    func retry(_ record: Download) {
        Task {
            if let id = record.id, await AppServices.downloadManager.retry(downloadId: id) {
                return
            }
            let request = StartDownloadRequest(
                url: record.url,
                title: record.title,
                formatSelector: record.formatSelector,
                outputDir: record.outputDir,
                outputFormat: AppSettings.outputFormat(),
                embedMetadata: AppSettings.embedMetadata(),
                cookiesBrowser: AppSettings.cookiesBrowser(),
                rateLimit: AppSettings.rateLimit(),
                subtitleLanguages: AppSettings.subtitleLanguages(),
                cookiesFile: AppSettings.cookiesFile()
            )
            do {
                try await AppServices.downloadManager.start(request)
            } catch {
                errorMessage = "\(t("library.retryError")): \(error)"
            }
        }
    }

    func open(_ path: String) {
        if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) {
            errorMessage = t("library.openError")
        }
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
