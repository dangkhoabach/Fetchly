import AppIntents
import FetchlyCore
import Foundation

/// Fetchly's actions in Shortcuts and Spotlight. They run in the app, which
/// macOS opens first when it isn't running.

struct DownloadLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.download.title"
    static let description = IntentDescription("intent.download.description")

    @Parameter(title: "intent.download.link")
    var link: URL

    /// The name of what was added: the file name or the video title.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let url = IncomingLinks.downloadLink(link.absoluteString) else {
            throw IntentFailure.notWebLink
        }
        // Already running, waiting or paused: adding it again would only
        // download it twice.
        if case .inQueue(_, let title) = try? AppServices.downloadRepo.duplicate(of: url) {
            return .result(value: title)
        }
        let request: StartDownloadRequest
        let kind: DownloadKind
        switch await LinkStarter.lookup(
            url, hostRules: OrganizationStore.shared.hostRules, client: AppServices.ytdlpClient,
            cookiesBrowser: AppSettings.cookiesBrowser(), cookiesFile: AppSettings.cookiesFile()
        ) {
        case .file(let file):
            (request, kind) = (LinkStarter.fileRequest(file), .http)
            // The other files of a Metalink go with it.
            for other in file.otherFiles {
                try await AppServices.downloadManager.start(LinkStarter.fileRequest(other), kind: .http)
            }
        case .media(let info):
            (request, kind) = (try LinkStarter.mediaRequest(url, info, audioOnly: false), .media)
        case .torrent:
            // Every file of it, as a link from batch mode.
            let offer = try await LinkStarter.loadTorrent(url)
            if case .inQueue(_, let title) = try? AppServices.downloadRepo.duplicate(ofTorrent: offer.info.infoHash) {
                return .result(value: title)
            }
            let request = LinkStarter.torrentRequest(offer)
            try await AppServices.downloadManager.start(request, kind: .torrent, torrentMetadata: offer.metadata)
            return .result(value: request.title)
        case .failed(let message):
            throw IntentFailure.message(message)
        }
        try await AppServices.downloadManager.start(request, kind: kind)
        return .result(value: request.title)
    }
}

struct PauseAllIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.pauseAll.title"
    static let description = IntentDescription("intent.pauseAll.description")

    func perform() async throws -> some IntentResult {
        await AppServices.downloadManager.pauseAll()
        return .result()
    }
}

struct ResumeAllIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.resumeAll.title"
    static let description = IntentDescription("intent.resumeAll.description")

    func perform() async throws -> some IntentResult {
        await AppServices.downloadManager.resumeAll()
        return .result()
    }
}

struct ListDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.list.title"
    static let description = IntentDescription("intent.list.description")

    /// One line for each download in the queue: its name, what it is doing
    /// and how far it is.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        var lines: [String] = []
        for download in (try? AppServices.downloadRepo.list()) ?? [] where download.status.isActive {
            var line = "\(download.title.isEmpty ? download.url : download.title): \(Self.statusText(download.status))"
            if let id = download.id, let snapshot = await AppServices.downloadManager.snapshot(downloadId: id),
               let written = snapshot.downloadedBytes, let total = snapshot.totalBytes, total > 0 {
                line += " \(Int(Double(written) / Double(total) * 100))%"
            }
            lines.append(line)
        }
        return .result(value: lines)
    }

    @MainActor
    private static func statusText(_ status: DownloadStatus) -> String {
        switch status {
        case .queued: t("queue.waiting")
        case .paused: t("queue.paused")
        case .finishing: t("queue.finishing")
        default: t("intent.list.downloading")
        }
    }
}

enum IntentFailure: Error, CustomLocalizedStringResourceConvertible {
    case notWebLink
    case message(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notWebLink: "intent.error.notWebLink"
        case .message(let text): "\(text)"
        }
    }
}

struct FetchlyShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: DownloadLinkIntent(),
            phrases: ["Download a link with \(.applicationName)"],
            shortTitle: "intent.download.title", systemImageName: "arrow.down.circle"
        )
        AppShortcut(
            intent: PauseAllIntent(),
            phrases: ["Pause downloads in \(.applicationName)"],
            shortTitle: "intent.pauseAll.title", systemImageName: "pause.circle"
        )
        AppShortcut(
            intent: ResumeAllIntent(),
            phrases: ["Resume downloads in \(.applicationName)"],
            shortTitle: "intent.resumeAll.title", systemImageName: "play.circle"
        )
        AppShortcut(
            intent: ListDownloadsIntent(),
            phrases: ["Show downloads in \(.applicationName)"],
            shortTitle: "intent.list.title", systemImageName: "list.bullet"
        )
    }
}
