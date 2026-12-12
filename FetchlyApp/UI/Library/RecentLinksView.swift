import FetchlyCore
import SwiftUI

/// The links fetched before, to fetch again.
struct RecentLinksView: View {
    @State private var viewModel = RecentLinksViewModel()
    @Bindable private var navigation = AppNavigationState.shared
    @State private var pendingDeleteRecent: UrlHistoryEntry?
    @State private var showClearRecentConfirm = false

    var body: some View {
        content
            .task(id: navigation.selectedSection == .recent) {
                if navigation.selectedSection == .recent { viewModel.refreshRecent() }
            }
            // Same guard as the other sections' toolbars: every section stays
            // mounted, and `.toolbar` content is collected whatever its
            // view's opacity.
            .toolbar {
                if navigation.selectedSection == .recent {
                    ToolbarItemGroup(placement: .automatic) {
                        NativeSearchField(text: $viewModel.recentSearch, placeholder: t("library.recentSearchPlaceholder"))
                            .frame(width: 200)
                        if !viewModel.recentLinks.isEmpty {
                            // Padding so a short word like "Clear all" isn't
                            // cramped against the pill's edges.
                            Button { showClearRecentConfirm = true } label: {
                                Text(t("library.recentClear")).padding(.horizontal, 4)
                            }
                        }
                    }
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
    private var content: some View {
        if viewModel.filteredRecent.isEmpty {
            ContentUnavailableView(t("library.recentEmpty"), systemImage: SidebarSection.recent.systemImage)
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
