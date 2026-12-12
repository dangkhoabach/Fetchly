import Foundation

/// Links that reach the app from outside it: a `fetchly://` link, text from
/// the Services menu or a drop, a `.webloc`, text or `.torrent` file.
public enum IncomingLinks {
    /// What a `fetchly://add?url=…&referrer=…` link asks for.
    public struct AddRequest: Equatable, Sendable {
        public var url: String
        /// The page the link was found on, when the sender said.
        public var referrer: String?
    }

    /// The download a `fetchly://` link asks for; nil for any other link, and
    /// for a target that isn't http(s), ftp(s) or a magnet link, so another app can't
    /// hand over a `file:` path or a script.
    public static func addRequest(from url: URL) -> AddRequest? {
        guard url.scheme?.lowercased() == "fetchly", url.host?.lowercased() == "add",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let target = items.first(where: { $0.name == "url" })?.value.flatMap(downloadLink)
        else { return nil }
        return AddRequest(url: target, referrer: items.first { $0.name == "referrer" }?.value.flatMap(webLink))
    }

    /// The http(s), ftp(s) and magnet links written out in a piece of text, in
    /// order, each once. A bare "example.com" doesn't count: in ordinary prose
    /// that is more often a name than a link.
    public static func links(in text: String) -> [String] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        var found: [(location: Int, link: String)] = detector.matches(in: text, range: whole).compactMap { match in
            guard let range = Range(match.range, in: text), text[range].contains("://"),
                  let link = match.url.flatMap({ webLink($0.absoluteString) })
            else { return nil }
            return (match.range.location, link)
        }
        // The detector doesn't know magnet links.
        found += magnetPattern.matches(in: text, range: whole).compactMap { match in
            Range(match.range, in: text).flatMap { magnetLink(String(text[$0])) }.map { (match.range.location, $0) }
        }
        var seen = Set<String>()
        return found.sorted { $0.location < $1.location }.map(\.link).filter { seen.insert($0).inserted }
    }

    private static let magnetPattern = try! NSRegularExpression(pattern: #"magnet:\?[^\s"'<>]+"#, options: .caseInsensitive)

    /// The links in a file dropped on the app: the address of a `.webloc`,
    /// or those written in a text file. Files over 1 MB are not read. A
    /// `.torrent` file is its own link, opened as a torrent.
    public static func links(inFile file: URL) -> [String] {
        if file.pathExtension.lowercased() == "torrent" { return [file.absoluteString] }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= 1_000_000, let data = try? Data(contentsOf: file) else { return [] }
        if file.pathExtension.lowercased() == "webloc" {
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            return (plist?["URL"] as? String).flatMap(webLink).map { [$0] } ?? []
        }
        return String(data: data, encoding: .utf8).map(links(in:)) ?? []
    }

    /// A link to download: http(s) or ftp(s) with a host, or a magnet link.
    public static func downloadLink(_ text: String) -> String? {
        webLink(text) ?? magnetLink(text)
    }

    /// The link itself when it is a magnet link naming a torrent by its hash.
    static func magnetLink(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("magnet:?"),
              let items = URLComponents(string: trimmed)?.queryItems,
              items.contains(where: { $0.name.lowercased() == "xt" && ($0.value ?? "").lowercased().hasPrefix("urn:bt") })
        else { return nil }
        return trimmed
    }

    /// The link itself when it is http(s) or ftp(s) with a host.
    static func webLink(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              ["http", "https", "ftp", "ftps"].contains(components.scheme?.lowercased() ?? ""),
              !(components.host ?? "").isEmpty
        else { return nil }
        return trimmed
    }
}
