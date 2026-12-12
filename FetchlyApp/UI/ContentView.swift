import FetchlyCore
import SwiftUI

/// Sidebar shell: one list of downloads filtered by state or kind, the
/// sources that add to it, and Settings as its own sidebar tab. Settings used to live in a separate `Settings {}` scene
/// (its own floating window on Cmd+,); the app menu's Cmd+, and the menu bar
/// tray's "Settings…" item both now just bring this window forward and
/// select this same tab instead, so there's exactly one Settings surface
/// regardless of entry point.
struct ContentView: View {
    @Bindable private var navigation = AppNavigationState.shared
    @FocusState private var sidebarFocused: Bool
    /// The sidebar groups folded away, by title key, one per line.
    @SceneStorage("sidebar.collapsed") private var collapsed = ""

    var body: some View {
        NavigationSplitView {
            List(selection: $navigation.selectedSection) {
                ForEach(SidebarSection.groups, id: \.titleKey) { group in
                    Section(isExpanded: expanded(group.titleKey)) {
                        ForEach(group.sections) { section in
                            // Every row's icon rendered accent-blue regardless of
                            // selection — the pill highlight was the only thing marking
                            // the current tab. Dimming unselected icons to `.secondary`
                            // (via the icon-only closure, so the label text's own color
                            // is untouched) makes the selected one read as "lit up"
                            // against them. The selected row itself is left un-tinted
                            // here — its pill background is already solid accent color,
                            // so forcing the icon to that same blue made it blend into
                            // its own background; leaving it alone lets the system give
                            // it the same white-on-accent treatment the row's text gets.
                            Label {
                                Text(section.label)
                            } icon: {
                                Image(systemName: section.systemImage)
                                    .foregroundStyle(section == navigation.selectedSection ? Color.primary : Color.secondary)
                            }
                            .badge(badge(for: section))
                            .tag(section)
                        }
                    } header: {
                        Text(t(group.titleKey))
                    }
                }
            }
            // Settings is pinned under the list, as in the author's other apps.
            // The list is long enough to scroll under it, so it gets a backing.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SidebarSettingsRow(title: Text(SidebarSection.settings.label), isSelected: navigation.selectedSection == .settings) {
                    navigation.selectedSection = .settings
                }
                .background(.bar)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
            .focused($sidebarFocused)
        } detail: {
            // Each section stays mounted (ZStack + opacity, not a `switch`):
            // a `switch` drops the hidden ones' views and their `@State`, so a
            // typed-but-unsubmitted channel or feed address or the list's
            // search text would reset the moment you switched away and back,
            // and the list's poll loop would stop. Every state and kind
            // filter is the same `TransfersView`, so its selection and search
            // carry across them. Settings is pure `@AppStorage`, nothing
            // transient to lose, so it is made lazily, over the others.
            ZStack {
                TransfersView()
                    .opacity(navigation.selectedSection.showsTransfers ? 1 : 0)
                    .allowsHitTesting(navigation.selectedSection.showsTransfers)
                ChannelsWatchView()
                    .opacity(navigation.selectedSection == .channels ? 1 : 0)
                    .allowsHitTesting(navigation.selectedSection == .channels)
                TorrentFeedsView()
                    .opacity(navigation.selectedSection == .feeds ? 1 : 0)
                    .allowsHitTesting(navigation.selectedSection == .feeds)
                RecentLinksView()
                    .opacity(navigation.selectedSection == .recent ? 1 : 0)
                    .allowsHitTesting(navigation.selectedSection == .recent)
                switch navigation.selectedSection {
                case .statistics: StatisticsView()
                case .settings: SettingsView()
                default: EmptyView()
                }
            }
        }
        .frame(minWidth: 700, minHeight: 420)
        .sheet(isPresented: $navigation.showAddDownload) { AddDownloadView() }
        // A link dropped anywhere on the window opens the Add sheet with it.
        // A browser's address bar gives a URL, other apps text.
        .onDrop(of: [.url, .plainText], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in LinkInbox.receive([url.absoluteString]) }
                }
            } else {
                _ = provider.loadObject(ofClass: NSString.self) { text, _ in
                    guard let text = text as? String else { return }
                    Task { @MainActor in LinkInbox.receive(IncomingLinks.links(in: text)) }
                }
            }
            return true
        }
        .onAppear { sidebarFocused = true }
        // Swapping the detail view (any sidebar click that actually changes
        // tabs) seems to drop first-responder status back off the sidebar's
        // List even though the window stays key — the pill then renders in
        // its "inactive window" gray style instead of accent blue, though
        // clicking blank sidebar space (no tab switch) keeps it blue. Explicit
        // `@FocusState` re-assigned right after every switch reclaims focus
        // for the sidebar instead of leaving it wherever the detail swap left it.
        .onChange(of: navigation.selectedSection) { _, _ in sidebarFocused = true }
    }

    /// Open unless the user folded it.
    private func expanded(_ key: String) -> Binding<Bool> {
        Binding(
            get: { !collapsed.split(separator: "\n").contains(Substring(key)) },
            set: { open in
                var keys = collapsed.split(separator: "\n").map(String.init).filter { $0 != key }
                if !open { keys.append(key) }
                collapsed = keys.joined(separator: "\n")
            }
        )
    }

    /// How many rows each state filter holds; nothing on the other rows.
    private func badge(for section: SidebarSection) -> Int {
        guard case .transfers(let filter) = section, filter != .all else { return 0 }
        return TransfersViewModel.shared.count(filter)
    }
}
