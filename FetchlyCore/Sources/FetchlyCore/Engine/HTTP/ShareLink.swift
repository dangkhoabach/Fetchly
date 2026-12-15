import Foundation

/// A link to a file host's share page, which shows a file behind a download
/// button instead of sending it. This finds what the button leads to, so
/// the HTTP engine fetches the file like any other.
enum ShareLink {
    /// Where a shared file is served from.
    struct Source: Sendable, Equatable {
        var url: URL
        /// The name and size when the host says them; otherwise the server
        /// at `url` does.
        var fileName: String?
        var size: Int64?
        /// Set when the host stores the file encrypted: its bytes are
        /// decrypted as they arrive.
        var cipher: AESCounter?
    }

    /// One file of a shared folder.
    struct Entry: Sendable, Equatable {
        /// The file's own share link.
        var url: String
        var fileName: String
        var size: Int64?
        /// Its folder below the download folder, from the shared folder's
        /// own name down.
        var folder: String
    }

    /// Nil for a link that is not the share page of one file. A download
    /// asks again at every start: Mega's addresses stop working after a while.
    static func source(of link: String, userAgent: String, megaAPI: URL = MegaLink.api) async throws -> Source? {
        if let mega = try MegaLink.parse(link) {
            return mega.isFolder ? nil : try await mega.source(api: megaAPI, userAgent: userAgent)
        }
        return URL(string: link).flatMap(GoogleDrive.directURL).map { Source(url: $0) }
    }

    /// The files of a shared folder, those of its subfolders included; nil
    /// for any other link.
    static func folder(of link: String, userAgent: String, megaAPI: URL = MegaLink.api) async throws -> [Entry]? {
        if let mega = try MegaLink.parse(link) {
            return mega.isFolder ? try await mega.entries(api: megaAPI, userAgent: userAgent) : nil
        }
        guard let folder = URL(string: link).flatMap(GoogleDrive.Folder.init) else { return nil }
        return try await folder.entries(userAgent: userAgent)
    }

    /// A folder path from the names a host sent, each made safe as a name.
    static func path(_ names: [String]) -> String {
        names.map(FilenameResolver.sanitize).map { $0.isEmpty ? "_" : $0 }.joined(separator: "/")
    }
}

enum ShareLinkError: Error, LocalizedError, Equatable {
    case megaNoKey
    case megaWrongKey
    case megaGone
    /// An error number of Mega's API, or the HTTP status it answered with.
    case mega(Int)
    case driveFolderNotShared
    case emptyFolder
    case pageInsteadOfFile

    var errorDescription: String? {
        switch self {
        case .megaNoKey:
            return "The Mega link has no key after the #, so the file can't be decrypted."
        case .megaWrongKey:
            return "The key in the Mega link doesn't open this file."
        case .megaGone:
            return "Mega no longer has this file or folder."
        case .mega(let code):
            return "Mega answered with error \(code)."
        case .driveFolderNotShared:
            return "Google Drive doesn't list this folder. It may not be shared with everyone who has the link."
        case .emptyFolder:
            return "The shared folder has no files."
        case .pageInsteadOfFile:
            return "The host sent a web page instead of the file. The file may be private, or over its download limit for now."
        }
    }
}

/// Google Drive and the Docs editors.
enum GoogleDrive {
    private static let hosts = ["drive.google.com", "docs.google.com", downloadHost]
    private static let downloadHost = "drive.usercontent.google.com"
    /// What each Docs editor exports to.
    private static let officeFormats = ["document": "docx", "spreadsheets": "xlsx", "presentation": "pptx"]

    /// The address behind the download button of a Drive file's page, with
    /// the "can't scan for viruses" question of large files already
    /// answered; for a Docs, Sheets or Slides file, its export in the Office
    /// format. Nil for any other link.
    static func directURL(of url: URL) -> URL? {
        guard let host = url.host?.lowercased(), hosts.contains(host) else { return nil }
        let parts = url.pathComponents
        // The address of the question page itself, as the browser shows it
        // for a large file: the same address with the answer. One that
        // carries an answer already is the file.
        if host == downloadHost {
            guard parts == ["/", "download"], query("id", of: url) != nil, query("confirm", of: url) == nil,
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            else { return nil }
            components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "confirm", value: "t")]
            return components.url
        }
        if let format = officeFormat(of: url), let id = id(in: parts) {
            return URL(string: "https://docs.google.com/\(parts[1])/d/\(id)/export?format=\(format)")
        }
        let fileID: String?
        if parts.contains("file") {
            fileID = id(in: parts)
        } else if host == "drive.google.com", parts == ["/", "open"] || parts == ["/", "uc"] {
            fileID = query("id", of: url).flatMap { isID($0) ? $0 : nil }
        } else {
            fileID = nil
        }
        guard let fileID else { return nil }
        var address = "https://drive.usercontent.google.com/download?id=\(fileID)&export=download&confirm=t"
        // Files shared before 2021 need the key their link carries.
        if let key = query("resourcekey", of: url), isID(key) { address += "&resourcekey=\(key)" }
        return URL(string: address)
    }

    /// "docx", "xlsx" or "pptx" for a link to a Docs, Sheets or Slides file
    /// that is not already an export.
    private static func officeFormat(of url: URL) -> String? {
        let parts = url.pathComponents
        guard url.host?.lowercased() == "docs.google.com", parts.count > 1, !parts.contains("export") else { return nil }
        return officeFormats[parts[1]]
    }

    /// The id after "/d/". A published document's "/d/e/…" has none.
    private static func id(in parts: [String]) -> String? {
        guard let marker = parts.firstIndex(of: "d"), marker + 1 < parts.count, parts[marker + 1] != "e",
              isID(parts[marker + 1])
        else { return nil }
        return parts[marker + 1]
    }

    private static func isID(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    private static func query(_ name: String, of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    /// A shared folder: drive.google.com/drive/folders/<id>.
    struct Folder: Sendable, Equatable {
        var id: String
        var resourceKey: String?

        init?(_ url: URL) {
            let parts = url.pathComponents
            guard url.host?.lowercased() == "drive.google.com", let marker = parts.firstIndex(of: "folders"),
                  marker + 1 < parts.count, GoogleDrive.isID(parts[marker + 1])
            else { return nil }
            id = parts[marker + 1]
            resourceKey = GoogleDrive.query("resourcekey", of: url).flatMap { GoogleDrive.isID($0) ? $0 : nil }
        }

        /// Drive's plain list of a folder, as it gives it for embedding in
        /// another page, read folder by folder.
        func entries(userAgent: String) async throws -> [ShareLink.Entry] {
            let session = URLSession(configuration: HTTPRequestHeaders.sessionConfiguration())
            defer { session.finishTasksAndInvalidate() }
            var entries: [ShareLink.Entry] = []
            try await Self.list(self, below: [], userAgent: userAgent, session: session, into: &entries)
            return entries
        }

        private static let entryPattern = try! NSRegularExpression(
            pattern: #"<div class="flip-entry" id="entry-[^"]*".*?<a href="([^"]+)".*?<div class="flip-entry-title">(.*?)</div>"#,
            options: .dotMatchesLineSeparators
        )
        private static let titlePattern = try! NSRegularExpression(pattern: "<title>(.*?)</title>", options: .dotMatchesLineSeparators)

        private static func list(
            _ folder: Folder, below parents: [String], userAgent: String, session: URLSession, into entries: inout [ShareLink.Entry]
        ) async throws {
            var address = "https://drive.google.com/embeddedfolderview?id=\(folder.id)"
            if let key = folder.resourceKey { address += "&resourcekey=\(key)" }
            var request = URLRequest(url: URL(string: address)!)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ShareLinkError.driveFolderNotShared }
            let html = String(decoding: data, as: UTF8.self)
            let whole = NSRange(html.startIndex..., in: html)
            func text(_ match: NSTextCheckingResult, _ group: Int) -> String {
                Range(match.range(at: group), in: html).map { HTMLLinks.decodeEntities(String(html[$0])) } ?? ""
            }
            let name = titlePattern.firstMatch(in: html, range: whole).map { text($0, 1) } ?? folder.id
            let path = parents + [name]
            for match in entryPattern.matches(in: html, range: whole) {
                guard let link = URL(string: text(match, 1)) else { continue }
                var title = text(match, 2)
                if let subfolder = Folder(link) {
                    try await list(subfolder, below: path, userAgent: userAgent, session: session, into: &entries)
                } else if GoogleDrive.directURL(of: link) != nil {
                    // A Docs file is listed by its title, without the type it exports to.
                    if let format = GoogleDrive.officeFormat(of: link), !title.lowercased().hasSuffix("." + format) {
                        title += "." + format
                    }
                    entries.append(ShareLink.Entry(url: link.absoluteString, fileName: title, size: nil, folder: ShareLink.path(path)))
                }
            }
        }
    }
}
