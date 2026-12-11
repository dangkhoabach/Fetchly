import AppKit
import FetchlyCore
import Observation

/// Ports `pages/Library.tsx`'s logic — both tabs (Downloads/Recent links).
@Observable
@MainActor
final class LibraryViewModel {
    enum Tab { case downloads, recent, statistics }
    enum StatusFilter: Hashable { case all, completed, failed }

    var tab: Tab = .downloads {
        didSet { if tab == .recent { refreshRecent() } }
    }
    private(set) var recentLinks: [UrlHistoryEntry] = []
    var recentSearch = ""
    var search = ""
    var categoryFilter: FileCategory?
    var statusFilter = StatusFilter.all
    var errorMessage: String?

    var filteredRecent: [UrlHistoryEntry] {
        let query = recentSearch.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return recentLinks }
        return recentLinks.filter { ($0.title + $0.url).lowercased().contains(query) }
    }

    /// Everything that isn't still active — a queued download hasn't happened
    /// yet, so it belongs in Queue rather than in history. Follows the
    /// database through `DownloadListStore`.
    var records: [Download] {
        DownloadListStore.shared.all.filter { !$0.status.isActive }
    }

    /// `records` narrowed by the toolbar: category, outcome and text, which
    /// matches the title, the link or the file's name.
    var filteredRecords: [Download] {
        let rules = OrganizationStore.shared.rules
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        return records.filter { record in
            if let categoryFilter, rules.category(of: record) != categoryFilter { return false }
            switch statusFilter {
            case .all: break
            case .completed: if record.status != .completed { return false }
            case .failed: if record.status != .error && record.status != .canceled { return false }
            }
            guard !query.isEmpty else { return true }
            return [record.title, record.url, record.outputPath ?? ""].contains { $0.lowercased().contains(query) }
        }
    }

    /// Nil goes back to the category the file itself suggests.
    func setCategory(_ id: Int64?, _ category: FileCategory?) {
        guard let id else { return }
        try? AppServices.downloadRepo.setCategory(id: id, category)
    }

    func start() {
        DownloadListStore.shared.start()
    }

    func refreshRecent() {
        recentLinks = (try? AppServices.urlHistoryRepo.list()) ?? recentLinks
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
    /// per-download choice made on Home, not a stored setting.
    func retry(_ record: Download) {
        Task {
            if let id = record.id, await AppServices.downloadManager.retry(downloadId: id) {
                AppNavigationState.shared.selectedSection = .queue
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
                AppNavigationState.shared.selectedSection = .queue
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

    /// Mirrors `Library.tsx::handleRefetch` — hands off to Home via shared
    /// navigation state instead of a router push.
    func refetch(_ url: String) {
        AppNavigationState.shared.pendingFetchUrl = url
        AppNavigationState.shared.selectedSection = .home
    }

    func deleteRecent(_ id: Int64) {
        try? AppServices.urlHistoryRepo.delete(id: id)
        refreshRecent()
    }

    func clearRecent() {
        try? AppServices.urlHistoryRepo.clear()
        refreshRecent()
    }
}
