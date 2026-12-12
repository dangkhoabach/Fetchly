import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Which app opens magnet links and .torrent files. Fetchly declares both
/// but takes them over only when the user asks here.
struct TorrentsSection: View {
    @State private var magnetHandler: URL?
    @State private var fileHandler: URL?

    private static let torrentType = UTType(importedAs: "org.bittorrent.torrent")
    /// Any magnet link: the system answers by its scheme.
    private static let sampleMagnet = URL(string: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000")!

    var body: some View {
        Section {
            LabeledContent(t("settings.torrents.handler")) {
                HStack {
                    Text(verbatim: handlerNames)
                        .foregroundStyle(.secondary)
                    Button(t("settings.torrents.makeDefault")) {
                        Task { await makeDefault() }
                    }
                    .disabled(isFetchly(magnetHandler) && isFetchly(fileHandler))
                }
            }
            Text(t("settings.torrents.handlerHint")).font(.caption).foregroundStyle(.secondary)
        } header: {
            Text(t("settings.section.torrents"))
        }
        .onAppear(perform: refresh)
    }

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
