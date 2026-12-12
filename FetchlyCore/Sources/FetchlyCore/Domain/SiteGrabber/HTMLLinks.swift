import Foundation

/// The links in a web page, without a full HTML parser: the attributes that
/// point somewhere, read with a pattern. Good enough for finding files and
/// pages; scripts that build links at run time are not seen.
enum HTMLLinks {
    struct Found: Equatable {
        /// Pages to follow: `<a>`, `<area>` and `<iframe>`.
        var pages: [URL] = []
        /// What a page loads or offers as a file: images, media, scripts,
        /// style sheets, `srcset` candidates.
        var resources: [URL] = []
    }

    // A tag name, then its attributes up to ">".
    private static let tagPattern = try! NSRegularExpression(
        pattern: #"<\s*([a-zA-Z][a-zA-Z0-9]*)\b([^>]*)>"#, options: []
    )
    private static let attributePattern = try! NSRegularExpression(
        pattern: #"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, options: []
    )

    static func extract(from html: String, base: URL) -> Found {
        var found = Found()
        var base = base
        var seen = Set<URL>()
        let text = html as NSString
        for match in tagPattern.matches(in: html, range: NSRange(location: 0, length: text.length)) {
            let tag = text.substring(with: match.range(at: 1)).lowercased()
            let attributes = Self.attributes(text.substring(with: match.range(at: 2)))
            if tag == "base", let href = attributes["href"], let resolved = URL(string: href, relativeTo: base)?.absoluteURL {
                base = resolved
                continue
            }
            var pageLinks: [String] = []
            var resourceLinks: [String] = []
            switch tag {
            case "a", "area":
                if let href = attributes["href"] { pageLinks.append(href) }
            case "iframe", "frame":
                if let src = attributes["src"] { pageLinks.append(src) }
            case "link":
                // Style sheets and icons are loaded; "next", "canonical" and
                // the like are pages.
                let rel = attributes["rel"]?.lowercased() ?? ""
                if let href = attributes["href"] {
                    if rel.contains("stylesheet") || rel.contains("icon") || rel.contains("preload") {
                        resourceLinks.append(href)
                    } else if rel.contains("next") || rel.contains("prev") {
                        pageLinks.append(href)
                    }
                }
            case "img", "script", "source", "video", "audio", "embed", "track", "input":
                if let src = attributes["src"] { resourceLinks.append(src) }
                if let poster = attributes["poster"] { resourceLinks.append(poster) }
            case "object":
                if let data = attributes["data"] { resourceLinks.append(data) }
            default:
                break
            }
            if let srcset = attributes["srcset"] {
                for candidate in srcset.split(separator: ",") {
                    if let first = candidate.split(whereSeparator: \.isWhitespace).first { resourceLinks.append(String(first)) }
                }
            }
            for (links, isPage) in [(pageLinks, true), (resourceLinks, false)] {
                for link in links {
                    guard let url = resolve(link, base: base), seen.insert(url).inserted else { continue }
                    if isPage { found.pages.append(url) } else { found.resources.append(url) }
                }
            }
        }
        return found
    }

    private static func attributes(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        let string = text as NSString
        for match in attributePattern.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            let name = string.substring(with: match.range(at: 1)).lowercased()
            let value = (2...4).lazy.map { match.range(at: $0) }.first { $0.location != NSNotFound }.map { string.substring(with: $0) }
            if let value, result[name] == nil { result[name] = decodeEntities(value) }
        }
        return result
    }

    /// The entities that appear in links: `&amp;` above all.
    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    /// An absolute http(s) link without its fragment; nil for mail, script
    /// and other links.
    static func resolve(_ link: String, base: URL) -> URL? {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
              let url = URL(string: trimmed, relativeTo: base)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.fragment = nil
        if components.path.isEmpty { components.path = "/" }
        return components.url
    }
}
