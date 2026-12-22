import AppKit
import FetchlyCore
import SwiftUI
import SystemConfiguration
import UniformTypeIdentifiers

/// Settings › Torrents: the session's network, its speed and seeding limits,
/// where torrents are saved, and which app opens magnet links and .torrent
/// files. Fetchly declares both but takes them over only when the user asks
/// here.
struct TorrentsSection: View {
    @State private var preferences = AppSettings.torrentPreferences()
    @State private var askBeforeQuitting = AppSettings.askBeforeQuittingTorrents()
    @State private var interfaces: [NetworkInterface] = []
    @State private var magnetHandler: URL?
    @State private var fileHandler: URL?
    @State private var ipFilterText = ""
    private var ipFilter: TorrentIPFilterLoader { TorrentIPFilterLoader.shared }

    private static let torrentType = UTType(importedAs: "org.bittorrent.torrent")
    /// Any magnet link: the system answers by its scheme.
    private static let sampleMagnet = URL(string: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000")!

    var body: some View {
        Section {
            folderPicker
            numberField(t("settings.torrents.port"), $preferences.port, width: 70)
            Text(t("settings.torrents.portHint")).font(.caption).foregroundStyle(Theme.tertiary)
            interfacePicker
            RowPicker(t("settings.torrents.connections"), selection: $preferences.maxConnections) {
                Text(t("settings.connections.automatic")).tag(0)
                ForEach([50, 100, 200, 400, 800], id: \.self) { Text("\($0)").tag($0) }
            }
            Toggle(t("settings.torrents.portMapping"), isOn: $preferences.portMapping)
            Toggle(t("settings.torrents.dht"), isOn: $preferences.dht)
            Toggle(t("settings.torrents.localDiscovery"), isOn: $preferences.localDiscovery)
            Toggle(t("settings.torrents.encryption"), isOn: $preferences.requireEncryption)
            Text(t("settings.torrents.networkHint")).font(.caption).foregroundStyle(Theme.tertiary)
            ipFilterRow

            Toggle(t("settings.torrents.partialNames"), isOn: Binding(
                get: { preferences.partialNames ?? false },
                set: { preferences.partialNames = $0 }
            ))
            Text(t("settings.torrents.partialNamesHint")).font(.caption).foregroundStyle(Theme.tertiary)

            numberField(t("settings.torrents.download"), kilobytes(\.downloadLimit), unit: "KB/s")
            numberField(t("settings.torrents.upload"), kilobytes(\.uploadLimit), unit: "KB/s")
            Text(t("settings.torrents.speedHint")).font(.caption).foregroundStyle(Theme.tertiary)

            Toggle(t("settings.torrents.seed"), isOn: $preferences.seeds)
            if preferences.seeds {
                limitRow(t("settings.torrents.ratio"), on: Binding(
                    get: { preferences.ratio != nil },
                    set: { preferences.ratio = $0 ? 1.0 : nil }
                )) {
                    TextField(t("settings.torrents.ratio"), value: Binding(
                        get: { preferences.ratio ?? 1.0 },
                        set: { preferences.ratio = max(0, $0) }
                    ), format: .number.precision(.fractionLength(0...2)))
                }
                limitRow(t("settings.torrents.time"), unit: t("settings.torrents.minutes"), on: Binding(
                    get: { preferences.seedingMinutes != nil },
                    set: { preferences.seedingMinutes = $0 ? 60 : nil }
                )) {
                    TextField(t("settings.torrents.time"), value: Binding(
                        get: { preferences.seedingMinutes ?? 60 },
                        set: { preferences.seedingMinutes = max(0, $0) }
                    ), format: .number)
                }
                Text(t("settings.torrents.seedHint")).font(.caption).foregroundStyle(Theme.tertiary)
            }

            Toggle(t("settings.torrents.askBeforeQuitting"), isOn: $askBeforeQuitting)

            LabeledContent(t("settings.torrents.handler")) {
                HStack {
                    Text(verbatim: handlerNames)
                        .foregroundStyle(Theme.tertiary)
                    Button(t("settings.torrents.makeDefault")) {
                        Task { await makeDefault() }
                    }
                    .disabled(isFetchly(magnetHandler) && isFetchly(fileHandler))
                }
            }
            Text(t("settings.torrents.handlerHint")).font(.caption).foregroundStyle(Theme.tertiary)
        } header: {
            Text(t("settings.section.torrents"))
        }
        .onAppear {
            refresh()
            interfaces = NetworkInterface.available()
            ipFilterText = preferences.ipFilterPath ?? ""
        }
        .onChange(of: preferences) { _, value in
            var value = value
            value.port = min(max(value.port, 0), 65_535)
            if value != preferences {
                preferences = value
                return
            }
            let filterChanged = value.ipFilterPath != AppSettings.torrentPreferences().ipFilterPath
            AppSettings.setTorrentPreferences(value)
            Task { await AppServices.downloadManager.setTorrentSettings(AppServices.torrentSettings) }
            if filterChanged { Task { await ipFilter.load() } }
        }
        .onChange(of: askBeforeQuitting) { _, on in AppSettings.setAskBeforeQuittingTorrents(on) }
    }

    // MARK: - Folder

    private var folderPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            RowPicker(t("settings.torrents.folder"), selection: Binding(
                get: { preferences.folder != nil },
                set: { custom in
                    if !custom {
                        preferences.folder = nil
                    } else if let picked = OutputDirWarningView.pickOutputDir(current: AppSettings.ensureOutputDir()) {
                        preferences.folder = picked
                    }
                }
            )) {
                Text(t("settings.torrents.folderCategories")).tag(false)
                Text(t("settings.torrents.folderCustom")).tag(true)
            }
            if let folder = preferences.folder {
                HStack {
                    Text(verbatim: folder)
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(t("settings.browse")) {
                        if let picked = OutputDirWarningView.pickOutputDir(current: folder) { preferences.folder = picked }
                    }
                }
                .font(.caption)
            }
        }
    }

    // MARK: - IP filter

    private var ipFilterRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(t("settings.torrents.ipFilter"), isOn: Binding(
                get: { preferences.ipFilterPath != nil },
                // On without a file until one is typed or chosen.
                set: { preferences.ipFilterPath = $0 ? ipFilterText : nil }
            ))
            if preferences.ipFilterPath != nil {
                HStack {
                    TextField(
                        t("settings.torrents.ipFilterFile"), text: $ipFilterText,
                        prompt: Text(t("settings.torrents.ipFilterPrompt"))
                    )
                    .labelsHidden()
                    .onSubmit { applyFilterPath() }
                    Button(t("settings.browse")) {
                        if let picked = Self.pickBlockList(current: ipFilterText.isEmpty ? nil : ipFilterText) {
                            ipFilterText = picked
                            applyFilterPath()
                        }
                    }
                    Button(t("settings.torrents.ipFilterReload")) { applyFilterPath() }
                }
                .font(.caption)
                switch ipFilter.status {
                case .off:
                    EmptyView()
                case .needsFile:
                    Text(t("settings.torrents.ipFilterNeedsFile")).font(.caption).foregroundStyle(Theme.tertiary)
                case .loading:
                    Text(t("settings.torrents.ipFilterLoading")).font(.caption).foregroundStyle(Theme.tertiary)
                case .loaded(let ranges, let skipped):
                    Text(skipped == 0
                        ? t("settings.torrents.ipFilterLoaded", ["count": "\(ranges)"])
                        : t("settings.torrents.ipFilterLoadedSkipped", ["count": "\(ranges)", "skipped": "\(skipped)"]))
                        .font(.caption).foregroundStyle(Theme.tertiary)
                case .failed(let message):
                    Text(t("settings.torrents.ipFilterFailed", ["message": message])).font(.caption).foregroundStyle(Theme.warning)
                }
            }
            Text(t("settings.torrents.ipFilterHint")).font(.caption).foregroundStyle(Theme.tertiary)
        }
    }

    /// Uses the typed path; the same path again reads the file again.
    private func applyFilterPath() {
        let path = (ipFilterText.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        ipFilterText = path
        if preferences.ipFilterPath == path {
            Task { await ipFilter.load() }
        } else {
            // Saved and read by the change handler.
            preferences.ipFilterPath = path
        }
    }

    /// A block list file: ipfilter.dat, a PeerGuardian .p2p list or plain text.
    private static func pickBlockList(current: String?) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let current { panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    // MARK: - Interface

    private var interfacePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            RowPicker(t("settings.torrents.interface"), selection: $preferences.interfaceName) {
                Text(t("settings.torrents.interfaceAny")).tag(String?.none)
                ForEach(interfaces) { interface in
                    Text(verbatim: interface.label).tag(String?.some(interface.id))
                }
                if let chosen = missingInterface {
                    Text(verbatim: chosen).tag(String?.some(chosen))
                }
            }
            if missingInterface != nil {
                Text(t("settings.torrents.interfaceMissing")).font(.caption).foregroundStyle(Theme.warning)
            } else {
                Text(t("settings.torrents.interfaceHint")).font(.caption).foregroundStyle(Theme.tertiary)
            }
        }
    }

    /// The chosen interface while it is down or gone, such as a VPN that
    /// isn't connected: torrents wait for it rather than use another.
    private var missingInterface: String? {
        guard let name = preferences.interfaceName, !interfaces.contains(where: { $0.id == name }) else { return nil }
        return name
    }

    // MARK: - Rows

    private func kilobytes(_ limit: WritableKeyPath<TorrentPreferences, Int64?>) -> Binding<Int> {
        Binding(
            get: { LimitUnit.kilobytesPerSecond.count(preferences[keyPath: limit]) },
            set: { preferences[keyPath: limit] = LimitUnit.kilobytesPerSecond.limit($0, was: preferences[keyPath: limit]) }
        )
    }

    private func numberField(_ title: String, _ value: Binding<Int>, unit: String? = nil, width: CGFloat = 90) -> some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, value: value, format: .number.grouping(.never))
                    .labelsHidden()
                    .accessibilityLabel(title)
                    .multilineTextAlignment(.trailing)
                    .frame(width: width)
                if let unit {
                    Text(verbatim: unit).foregroundStyle(Theme.tertiary)
                }
            }
        }
    }

    private func limitRow<Field: View>(
        _ title: String, unit: String? = nil, on: Binding<Bool>, @ViewBuilder field: () -> Field
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    field()
                        .labelsHidden()
                        .accessibilityLabel(title)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                    if let unit { Text(unit).foregroundStyle(Theme.tertiary) }
                }
                .disabled(!on.wrappedValue)
                Toggle(title, isOn: on).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
        }
    }

    // MARK: - Default app

    private var handlerNames: String {
        let names = [magnetHandler, fileHandler].map { url in
            url.map { FileManager.default.displayName(atPath: $0.path) } ?? t("settings.torrents.handlerNone")
        }
        return names[0] == names[1] ? names[0] : names.joined(separator: ", ")
    }

    private func isFetchly(_ app: URL?) -> Bool {
        app.flatMap { Bundle(url: $0)?.bundleIdentifier } == Bundle.main.bundleIdentifier
    }

    private func refresh() {
        magnetHandler = NSWorkspace.shared.urlForApplication(toOpen: Self.sampleMagnet)
        fileHandler = NSWorkspace.shared.urlForApplication(toOpen: Self.torrentType)
    }

    /// macOS asks the user to confirm each change.
    private func makeDefault() async {
        let app = Bundle.main.bundleURL
        try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "magnet")
        try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: Self.torrentType)
        refresh()
    }
}

/// A network interface torrents can be held to.
struct NetworkInterface: Identifiable, Hashable {
    /// The BSD name, such as "en0" or "utun4".
    let id: String
    let displayName: String?

    var label: String {
        displayName.map { "\($0) (\(id))" } ?? id
    }

    /// Interfaces that are up with an IPv4 address or an IPv6 one beyond the
    /// link, leaving out loopback; named as System Settings names them where
    /// it knows them. A VPN's tunnel has no such name and shows as itself.
    static func available() -> [NetworkInterface] {
        var names: [String] = []
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var cursor = first
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = entry.ifa_addr else { continue }
            let usable = switch Int32(address.pointee.sa_family) {
            case AF_INET: true
            case AF_INET6:
                address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                    // fe80::/10 reaches only the same link.
                    let bytes = pointer.pointee.sin6_addr.__u6_addr.__u6_addr8
                    return !(bytes.0 == 0xFE && bytes.1 & 0xC0 == 0x80)
                }
            default: false
            }
            let name = String(cString: entry.ifa_name)
            if usable, !names.contains(name) { names.append(name) }
        }
        let known = (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []).reduce(into: [String: String]()) { known, interface in
            if let name = SCNetworkInterfaceGetBSDName(interface) as String?,
               let display = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? {
                known[name] = display
            }
        }
        return names.map { NetworkInterface(id: $0, displayName: known[$0]) }
    }
}
