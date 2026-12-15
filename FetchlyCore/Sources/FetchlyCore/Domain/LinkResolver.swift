import Foundation

/// What a file link says about itself before it is downloaded.
public struct FileLinkInfo: Sendable, Equatable {
    public var url: String
    public var fileName: String
    public var size: Int64?
    public var contentType: String?
    /// The server answered a range request, so a pause or a lost connection
    /// continues instead of starting over.
    public var canResume: Bool
    /// Other addresses of the same file, from a Metalink.
    public var mirrors: [String] = []
    /// A hash a Metalink lists for the file, as "sha256:<hex>".
    public var checksum: String?
    /// The other files of a Metalink that lists several, or of a shared
    /// folder.
    public var otherFiles: [FileLinkInfo] = []
    /// For a file of a shared folder: its folder below the download folder,
    /// from the shared folder's own name down.
    public var folder: String?
}

public enum LinkKind: Sendable, Equatable {
    /// A file served as it is, over HTTP or FTP: the HTTP engine downloads it.
    case file(FileLinkInfo)
    /// A page for yt-dlp to read.
    case media
    case torrent
    /// A file host's share link that can't be downloaded, with the reason.
    case unavailable(String)
}

/// Decides how a pasted link is downloaded. Known video sites go to yt-dlp
/// at once; anything else is asked for its first byte, and a reply that is
/// not a web page, or is sent as an attachment, is a file. A file host's
/// share page is asked for the file behind its download button.
public enum LinkResolver {
    /// Sites yt-dlp reads, with the label Home shows for them.
    static let mediaPlatforms: [(suffixes: [String], label: String)] = [
        (["youtube.com", "youtu.be"], "YouTube"),
        (["facebook.com", "fb.watch"], "Facebook"),
        (["instagram.com"], "Instagram"),
        (["tiktok.com"], "TikTok"),
        (["twitter.com", "x.com"], "Twitter/X"),
    ]

    public static func platform(of url: String) -> String? {
        guard let host = URLComponents(string: url)?.host?.lowercased() else { return nil }
        for (suffixes, label) in mediaPlatforms where suffixes.contains(where: { host == $0 || host.hasSuffix(".\($0)") }) {
            return label
        }
        return nil
    }

    /// The kind when the link alone tells it; nil when the server must be asked.
    public static func kindWithoutAsking(_ url: String) -> LinkKind? {
        let lowered = url.lowercased()
        if lowered.hasPrefix("magnet:") { return .torrent }
        // A .torrent file on an FTP server is fetched as a file.
        if let path = URLComponents(string: url)?.path.lowercased(), path.hasSuffix(".torrent"), !FTPClient.handles(url) {
            return .torrent
        }
        if platform(of: url) != nil { return .media }
        return nil
    }

    /// Asks the server when needed, with the headers of its server rule. A
    /// server that doesn't answer in time, or answers with an error, leaves
    /// the link to yt-dlp, which says itself when it can't read it.
    public static func resolve(
        _ url: String, userAgent: String, credentials: (any HTTPCredentialProvider)? = nil,
        hostRules: [HostRule] = [], timeout: Duration = .seconds(10)
    ) async -> LinkKind {
        if let kind = kindWithoutAsking(url) { return kind }
        if FTPClient.handles(url) {
            return .file(await FTPClient.linkInfo(url, timeout: Int(timeout.components.seconds)))
        }
        guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else {
            return .media
        }
        let split = HTTPAuthentication.split(parsed)
        let shared: ShareLink.Source?
        do {
            if let entries = try await ShareLink.folder(of: url, userAgent: userAgent) {
                guard let files = sharedFolder(entries) else { throw ShareLinkError.emptyFolder }
                return .file(files)
            }
            shared = try await ShareLink.source(of: url, userAgent: userAgent)
        } catch {
            return .unavailable(error.localizedDescription)
        }
        if let shared, let name = shared.fileName {
            return .file(FileLinkInfo(url: url, fileName: name, size: shared.size, contentType: nil, canResume: true))
        }
        // The download keeps the share link and finds the file again when it starts.
        let requestURL = shared?.url ?? split.url
        let headers = parsed.host.flatMap { HostRule.matching($0, in: hostRules)?.headers } ?? [:]
        if Metalink.isMetalink(path: parsed.path, contentType: nil),
           let files = await metalink(requestURL, headers: headers, userAgent: userAgent) {
            return .file(files)
        }
        let probe = await withTaskGroup(of: ProbeResult?.self) { group in
            group.addTask {
                try? await HTTPProbe.probe(
                    requestURL, headers: headers, userAgent: userAgent, signIn: split.signIn, credentials: credentials
                )
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let probe else { return .media }
        if Metalink.isMetalink(path: "", contentType: probe.contentType),
           let files = await metalink(requestURL, headers: headers, userAgent: userAgent) {
            return .file(files)
        }
        return decide(probe, url: url)
    }

    /// A shared folder's first file, with the others in `otherFiles`; nil
    /// when it has none. Each keeps its own share link.
    static func sharedFolder(_ entries: [ShareLink.Entry]) -> FileLinkInfo? {
        let links = entries.map {
            FileLinkInfo(url: $0.url, fileName: $0.fileName, size: $0.size, contentType: nil, canResume: true, folder: $0.folder)
        }
        guard var first = links.first else { return nil }
        first.otherFiles = Array(links.dropFirst())
        return first
    }

    /// A Metalink's first file, with its mirrors and hash, and the others in
    /// `otherFiles`; nil when it can't be read.
    static func metalink(_ url: URL, headers: [String: String], userAgent: String) async -> FileLinkInfo? {
        var request = URLRequest(url: url, timeoutInterval: 20)
        HTTPRequestHeaders.apply(headers, userAgent: userAgent, to: &request)
        let session = URLSession(configuration: HTTPRequestHeaders.sessionConfiguration())
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8 << 20,
              let files = try? Metalink.parse(data)
        else { return nil }
        let links = files.map { file in
            FileLinkInfo(
                url: file.urls[0], fileName: file.name, size: file.size, contentType: nil, canResume: file.size != nil,
                mirrors: Array(file.urls.dropFirst()), checksum: file.checksum?.text
            )
        }
        var first = links[0]
        first.otherFiles = Array(links.dropFirst())
        return first
    }

    /// Web pages and stream playlists are for yt-dlp, a .torrent file is a
    /// torrent; everything else a server sends is a file.
    static func decide(_ probe: ProbeResult, url: String) -> LinkKind {
        let type = probe.contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        if type == "application/x-bittorrent" { return .torrent }
        let attachment = probe.contentDisposition?.lowercased().contains("attachment") == true
        let pageOrStream = ["text/html", "application/xhtml+xml", "application/vnd.apple.mpegurl",
                            "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl", "application/dash+xml"]
        guard attachment || (type.map { !pageOrStream.contains($0) } ?? false) else { return .media }
        return .file(FileLinkInfo(
            url: url,
            fileName: FilenameResolver.resolve(
                contentDisposition: probe.contentDisposition, finalURL: probe.finalURL, contentType: probe.contentType
            ),
            size: probe.total, contentType: type, canResume: probe.acceptsRanges
        ))
    }
}
