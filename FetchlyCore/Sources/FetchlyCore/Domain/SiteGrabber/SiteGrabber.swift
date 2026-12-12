import Foundation

/// What the site grabber found: a page it read or a file a page links to,
/// with where it goes under the site's folder.
public struct SiteFile: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case images, documents, media, archives, pages, other
    }

    public var url: URL
    public var kind: Kind
    /// The site's folder (its host), then the folders of the link's path.
    public var folder: String
    public var name: String
    public var id: URL { url }
}

public struct SiteGrabOptions: Sendable, Equatable {
    /// 0 reads the page itself; each step more follows its links one page further.
    public var depth: Int
    /// Follow only pages of the starting site (its host and subdomains).
    /// Files the pages show or offer count from any server.
    public var sameSite: Bool
    public var maxPages: Int
    public var userAgent: String
    /// Between two pages, so the site isn't hammered.
    public var pause: Duration

    public init(depth: Int, sameSite: Bool = true, maxPages: Int = 200, userAgent: String, pause: Duration = .milliseconds(250)) {
        self.depth = depth
        self.sameSite = sameSite
        self.maxPages = maxPages
        self.userAgent = userAgent
        self.pause = pause
    }
}

public struct SiteGrabProgress: Sendable, Equatable {
    public var pagesRead: Int
    public var filesFound: Int
}

/// Reads a page, or says it is not one. Abstracted for the tests.
public protocol PageFetching: Sendable {
    /// The content when it is text (a page or robots.txt) of at most
    /// `limit` bytes, with the address it ended at; `body` is nil for
    /// anything else. Nil when the server can't be reached or says no.
    func fetch(_ url: URL, userAgent: String, limit: Int) async -> (finalURL: URL, contentType: String?, body: Data?)?
}

public struct URLSessionPageFetcher: PageFetching {
    public init() {}

    public func fetch(_ url: URL, userAgent: String, limit: Int) async -> (finalURL: URL, contentType: String?, body: Data?)? {
        var request = URLRequest(url: url, timeoutInterval: 20)
        HTTPRequestHeaders.apply([:], userAgent: userAgent, to: &request)
        let configuration = HTTPRequestHeaders.sessionConfiguration()
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        let type = http.value(forHTTPHeaderField: "Content-Type")
        let finalURL = http.url ?? url
        guard let mime = http.mimeType?.lowercased(), mime.hasPrefix("text/") || mime == "application/xhtml+xml" else {
            return (finalURL, type, nil)
        }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { return (finalURL, type, nil) }
            }
        } catch {
            return nil
        }
        return (finalURL, type, data)
    }
}

/// Finds the files of a page, or of a site down to a depth, the way IDM's
/// Site Grabber does: pages are read breadth first, robots.txt is
/// respected, and a short pause separates two pages.
public struct SiteGrabber: Sendable {
    let fetcher: any PageFetching

    public init(fetcher: any PageFetching = URLSessionPageFetcher()) {
        self.fetcher = fetcher
    }

    static let pageExtensions: Set = ["", "html", "htm", "xhtml", "shtml", "php", "asp", "aspx", "jsp", "cfm", "cgi"]
    static let kinds: [SiteFile.Kind: Set<String>] = [
        .images: ["jpg", "jpeg", "png", "gif", "webp", "svg", "bmp", "tif", "tiff", "heic", "avif", "ico"],
        .documents: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "txt", "rtf", "csv", "epub", "md"],
        .media: ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "mp4", "m4v", "mov", "mkv", "webm", "avi"],
        .archives: ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "dmg", "iso", "pkg", "exe", "msi", "apk", "deb", "rpm"],
    ]

    /// Every page read and every file found, in the order found; stops early
    /// when the task is cancelled, with what it has.
    public func scan(
        _ start: URL, options: SiteGrabOptions, progress: @escaping @Sendable (SiteGrabProgress) -> Void = { _ in }
    ) async -> [SiteFile] {
        guard let start = HTMLLinks.resolve(start.absoluteString, base: start), let startHost = start.host?.lowercased() else {
            return []
        }
        var queue: [(url: URL, depth: Int)] = [(start, 0)]
        var queued: Set<URL> = [start]
        var pagesRead = 0
        var found: [SiteFile] = []
        var known: Set<URL> = []
        var robots: [String: RobotsRules] = [:]

        func add(_ url: URL, page: Bool) {
            guard known.insert(url).inserted else { return }
            found.append(Self.file(url, page: page))
        }

        while !queue.isEmpty, pagesRead < options.maxPages, !Task.isCancelled {
            let (url, depth) = queue.removeFirst()
            guard let host = url.host?.lowercased() else { continue }
            if robots[host] == nil { robots[host] = await rules(for: url, userAgent: options.userAgent) }
            let path = url.path.isEmpty ? "/" : url.path + (url.query.map { "?" + $0 } ?? "")
            guard robots[host]?.allows(path) != false else { continue }
            if pagesRead > 0 { try? await Task.sleep(for: options.pause) }
            guard let response = await fetcher.fetch(url, userAgent: options.userAgent, limit: 5 << 20) else { continue }
            let type = response.contentType?.lowercased() ?? ""
            guard let body = response.body, type.contains("html") else {
                // Not a page after all: a file behind a page-like address.
                add(url, page: false)
                continue
            }
            pagesRead += 1
            add(url, page: true)
            let links = HTMLLinks.extract(from: String(decoding: body, as: UTF8.self), base: response.finalURL)
            for resource in links.resources { add(resource, page: false) }
            for link in links.pages {
                let ext = link.pathExtension.lowercased()
                if !Self.pageExtensions.contains(ext) {
                    add(link, page: false)
                } else if depth < options.depth, !queued.contains(link),
                          !options.sameSite || Self.sameSite(link.host?.lowercased() ?? "", startHost) {
                    queued.insert(link)
                    queue.append((link, depth + 1))
                }
            }
            progress(SiteGrabProgress(pagesRead: pagesRead, filesFound: found.count - pagesRead))
        }
        return found
    }

    private func rules(for url: URL, userAgent: String) async -> RobotsRules {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return .everything }
        components.path = "/robots.txt"
        components.query = nil
        guard let robotsURL = components.url,
              let response = await fetcher.fetch(robotsURL, userAgent: userAgent, limit: 512 << 10),
              let body = response.body
        else { return .everything }
        return RobotsRules.parse(String(decoding: body, as: UTF8.self))
    }

    static func sameSite(_ host: String, _ start: String) -> Bool {
        func bare(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
        let (host, start) = (bare(host), bare(start))
        return host == start || host.hasSuffix("." + start)
    }

    /// Where a link goes under the site's folder: its path's folders, each
    /// made safe, and a name; a page without a name becomes index.html, one
    /// without an extension gets .html, a query becomes part of the name.
    static func file(_ url: URL, page: Bool) -> SiteFile {
        // URL.path drops a final "/", which says the link is a folder.
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path
        var parts = path.split(separator: "/").map { FilenameResolver.sanitize(String($0)) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        var name = path.hasSuffix("/") || parts.isEmpty ? "" : parts.removeLast()
        if name.isEmpty { name = page ? "index.html" : "download" }
        if let query = url.query, !query.isEmpty {
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            let suffix = FilenameResolver.sanitize(query).prefix(60)
            name = ext.isEmpty ? "\(base)_\(suffix)" : "\(base)_\(suffix).\(ext)"
        }
        let ext = (name as NSString).pathExtension.lowercased()
        if page, !["html", "htm", "xhtml", "shtml"].contains(ext) { name += ".html" }
        let host = FilenameResolver.sanitize(url.host ?? "site")
        let kind: SiteFile.Kind = page ? .pages : kinds.first { $0.value.contains(ext) }?.key ?? .other
        return SiteFile(url: url, kind: kind, folder: ([host] + parts).joined(separator: "/"), name: name)
    }
}
