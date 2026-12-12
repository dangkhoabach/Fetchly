import FetchlyCore
import Observation

/// The links fetched before, newest first, to fetch again or forget.
@Observable
@MainActor
final class RecentLinksViewModel {
    private(set) var recentLinks: [UrlHistoryEntry] = []
    var recentSearch = ""

    var filteredRecent: [UrlHistoryEntry] {
        let query = recentSearch.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return recentLinks }
        return recentLinks.filter { ($0.title + $0.url).lowercased().contains(query) }
    }

    func refreshRecent() {
        recentLinks = (try? AppServices.urlHistoryRepo.list()) ?? recentLinks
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
