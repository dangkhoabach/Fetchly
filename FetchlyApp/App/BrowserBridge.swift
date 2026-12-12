import AppKit
import FetchlyCore

/// Fetchly's end of the browser extension: the manifests that let each
/// browser start the host in Contents/Helpers, and the socket the host
/// passes the extension's messages through.
@MainActor
enum BrowserBridge {
    private static var server: BrowserBridgeServer?

    /// Writes the manifests again, since the app may have moved, and opens
    /// the socket. Off in Settings: neither.
    static func start() {
        guard AppSettings.browserIntegration(), server == nil else { return }
        NativeHostManifests.install(hostPath: hostPath, in: manifestRoot)
        let bundleID = Bundle.main.bundleIdentifier ?? "com.dangkhoabach.dkb-downloader"
        let server = BrowserBridgeServer(path: SharedLocations.hostSocketPath(bundleID: bundleID)) { command, peer in
            await handle(command, from: peer)
        }
        do {
            try server.start()
            self.server = server
        } catch {
            NSLog("Fetchly: browser channel didn't open: \(error)")
        }
    }

    /// Takes the manifests away too, so browsers stop starting the host.
    static func stop() {
        server?.stop()
        server = nil
        NativeHostManifests.remove(in: manifestRoot)
    }

    private static var hostPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fetchly-host").path
    }

    /// Application Support, where each browser looks for manifests.
    static var manifestRoot: URL {
        #if DEBUG
        // A development build with its own data folder keeps its manifests
        // there, out of the browsers the owner uses.
        if let override = ProcessInfo.processInfo.environment["FETCHLY_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).appendingPathComponent("Browsers")
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    // MARK: - Commands

    private static func handle(_ command: BrowserCommand, from peer: BrowserBridgeServer.Peer) async -> BrowserReply {
        noteBrowser(of: peer)
        switch command {
        case .hello:
            return .hello(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        case .capture(let capture):
            return await take(capture)
        case .open(let urls, let referrer):
            LinkInbox.receive(urls, referrer: referrer)
            return .ok
        case .recent:
            return .recent(await recentItems())
        case .pause(let id):
            return await AppServices.downloadManager.pause(downloadId: id) ? .ok : .failure(.failed)
        case .resume(let id):
            return await AppServices.downloadManager.resume(downloadId: id) ? .ok : .failure(.failed)
        }
    }

    /// A download the browser started: it goes straight into the queue, as
    /// the user already chose to download it there. Past the deadline the
    /// browser has it back, and taking it too would download it twice.
    private static func take(_ capture: BrowserCapture) async -> BrowserReply {
        guard Date() < capture.deadline else { return .failure(.late) }
        if case .inQueue = try? AppServices.downloadRepo.duplicate(of: capture.url) { return .ok }
        let fileName = capture.fileName
        let request = StartDownloadRequest(
            url: capture.url, title: fileName ?? URL(string: capture.url)?.lastPathComponent ?? capture.url,
            formatSelector: "",
            outputDir: LinkStarter.outputDir(fileName: fileName, url: capture.url, contentType: capture.mimeType),
            outputFormat: "", fileName: fileName, headers: capture.headers.isEmpty ? nil : capture.headers,
            referrer: capture.referrer
        )
        do {
            try await AppServices.downloadManager.start(request, kind: .http)
            return .ok
        } catch {
            return .failure(.failed, "\(error)")
        }
    }

    /// The five latest downloads, newest first.
    private static func recentItems() async -> [BrowserReply.Item] {
        var items: [BrowserReply.Item] = []
        for download in ((try? AppServices.downloadRepo.list()) ?? []).prefix(5) {
            guard let id = download.id else { continue }
            var item = BrowserReply.Item(
                id: id, title: download.title.isEmpty ? download.url : download.title, status: download.status.rawValue
            )
            if download.status == .completed {
                item.percent = 100
            } else if download.status.isActive, let progress = await AppServices.downloadManager.snapshot(downloadId: id)?.progress {
                item.percent = Double(progress.percent.replacingOccurrences(of: "%", with: "")
                    .replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces))
                item.speed = progress.speed.isEmpty ? nil : progress.speed
            }
            items.append(item)
        }
        return items
    }

    // MARK: - Browsers seen

    /// When each browser last talked to the app, for Settings.
    static func lastSeen() -> [String: Date] {
        AppSettings.browsersSeen()
    }

    private static func noteBrowser(of peer: BrowserBridgeServer.Peer) {
        guard let app = BrowserBridgeServer.parentApp(of: peer.pid),
              let bundleID = Bundle(url: app)?.bundleIdentifier,
              let browser = NativeHostManifests.browsers.first(where: { $0.bundleIDs.contains(bundleID) })
        else { return }
        AppSettings.setBrowserSeen(browser.name, at: Date())
    }
}
