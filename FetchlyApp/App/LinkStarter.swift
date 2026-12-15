import FetchlyCore
import Foundation

/// Turns a link into a download without asking anything: a file as the
/// server names it, a video at its best quality. Batch mode and the
/// Shortcuts action both start links this way.
enum LinkStarter {
    /// What a link turned out to be.
    enum Lookup: Sendable {
        case file(FileLinkInfo)
        case media(VideoInfo)
        case torrent
        case failed(String)
    }

    /// Asks the server first, then yt-dlp for a page.
    static func lookup(
        _ url: String, hostRules: [HostRule], client: YtdlpClient, cookiesBrowser: String?, cookiesFile: String?
    ) async -> Lookup {
        switch await LinkResolver.resolve(
            url, userAgent: AppServices.userAgent, credentials: KeychainHTTPCredentials(), hostRules: hostRules
        ) {
        case .file(let link): return .file(link)
        case .torrent: return .torrent
        case .unavailable(let reason): return .failed(reason)
        case .media: break
        }
        do {
            return .media(try await client.fetchVideoInfo(url: url, cookiesBrowser: cookiesBrowser, cookiesFile: cookiesFile).info)
        } catch {
            return .failed("\(error)")
        }
    }

    /// The folder of the download's category.
    @MainActor
    static func outputDir(
        fileName: String?, url: String, contentType: String? = nil, isMedia: Bool = false, audioOnly: Bool = false
    ) -> String {
        let organization = OrganizationStore.shared
        return organization.outputDir(for: organization.rules.classify(
            fileName: fileName, url: url, contentType: contentType, isMedia: isMedia, audioOnly: audioOnly
        ))
    }

    /// The file, with its mirrors and hash from a Metalink; `outputDir`
    /// nil puts it in its category's folder. A file of a shared folder goes
    /// into the folder's own layout below that.
    @MainActor
    static func fileRequest(_ link: FileLinkInfo, outputDir: String? = nil) -> StartDownloadRequest {
        StartDownloadRequest(
            url: link.url, title: link.fileName, formatSelector: "",
            outputDir: folder(
                of: link, in: outputDir ?? Self.outputDir(fileName: link.fileName, url: link.url, contentType: link.contentType)
            ),
            outputFormat: "", fileName: link.fileName, checksum: link.checksum,
            mirrors: link.mirrors.isEmpty ? nil : link.mirrors
        )
    }

    /// Where the file goes below `base`: for a file of a shared folder, the
    /// folder it is in there.
    static func folder(of link: FileLinkInfo, in base: String) -> String {
        link.folder.map { (base as NSString).appendingPathComponent($0) } ?? base
    }

    /// A torrent's link loaded into what it holds: a magnet link's metadata
    /// from its peers, a .torrent file from disk or its server.
    @MainActor
    static func loadTorrent(_ link: String) async throws -> TorrentOffer {
        let headers = URL(string: link)?.host.flatMap { HostRule.matching($0, in: OrganizationStore.shared.hostRules)?.headers }
        return try await AppServices.downloadManager.loadTorrent(link, userAgent: AppServices.userAgent, headers: headers ?? [:])
    }

    /// The folder of Settings › Torrents, else the category's.
    @MainActor
    static func torrentDir(_ offer: TorrentOffer) -> String {
        AppSettings.torrentPreferences().folder ?? outputDir(fileName: offer.info.name, url: offer.magnet)
    }

    /// The torrent under its magnet link, into the folder its name belongs
    /// to. `priorities` has one value per file, 0 skipping it; nil takes them
    /// all.
    @MainActor
    static func torrentRequest(
        _ offer: TorrentOffer, outputDir: String? = nil, priorities: [UInt8]? = nil, sequential: Bool = false,
        referrer: String? = nil
    ) -> StartDownloadRequest {
        StartDownloadRequest(
            url: offer.magnet, title: offer.info.name, formatSelector: "",
            outputDir: outputDir ?? torrentDir(offer), outputFormat: "",
            referrer: referrer, filePriorities: priorities, sequential: sequential ? true : nil
        )
    }

    /// The best video with its sound, or only the best sound.
    @MainActor
    static func mediaRequest(_ url: String, _ info: VideoInfo, audioOnly: Bool) throws -> StartDownloadRequest {
        let selector: String
        if audioOnly {
            selector = "bestaudio/best"
        } else {
            guard let best = info.formats.filter(\.hasVideo).max(by: { ($0.height ?? 0) < ($1.height ?? 0) }) else {
                throw YtdlpError.processFailed(t("home.noFormatSelected"))
            }
            selector = best.hasAudio ? best.formatId : "\(best.formatId)+bestaudio/best"
        }
        return StartDownloadRequest(
            url: url, title: info.title, formatSelector: selector,
            outputDir: outputDir(fileName: nil, url: url, isMedia: true, audioOnly: audioOnly),
            outputFormat: AppSettings.outputFormat(),
            embedMetadata: AppSettings.embedMetadata(), audioOnly: audioOnly,
            cookiesBrowser: AppSettings.cookiesBrowser(),
            rateLimit: AppSettings.rateLimit(), subtitleLanguages: AppSettings.subtitleLanguages(),
            // Not split-chapters: that toggle is driven by the fetched
            // video's own chapter count, which nobody sees from here.
            // Carrying the single-download toggle over silently would apply
            // a setting they can't see.
            cookiesFile: AppSettings.cookiesFile()
        )
    }
}
