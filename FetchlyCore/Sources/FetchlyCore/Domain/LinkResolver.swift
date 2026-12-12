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
}

public enum LinkKind: Sendable, Equatable {
    /// A file served as it is, over HTTP or FTP: the HTTP engine downloads it.
    case file(FileLinkInfo)
    /// A page for yt-dlp to read.
    case media
    case torrent
}

/// Decides how a pasted link is downloaded. Known video sites go to yt-dlp
/// at once; anything else is asked for its first byte, and a reply that is
/// not a web page, or is sent as an attachment, is a file.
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
        let requestURL = split.url
        let headers = parsed.host.flatMap { HostRule.matching($0, in: hostRules)?.headers } ?? [:]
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
        return decide(probe, url: url)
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
