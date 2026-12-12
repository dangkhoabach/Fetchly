import Foundation

/// One entry of an RSS or Atom feed, with the torrent it points to.
public struct FeedItem: Equatable, Sendable {
    /// What the feed calls the entry: its guid or id, else its link.
    public var id: String
    public var title: String
    /// A magnet link or the address of a .torrent file; nil when the entry
    /// has neither.
    public var torrentLink: String?
}

public struct ParsedFeed: Equatable, Sendable {
    public var title: String
    /// In the feed's order, usually newest first.
    public var items: [FeedItem]
}

public enum FeedError: Error, LocalizedError, Equatable {
    case notAFeed

    public var errorDescription: String? {
        "This address is not an RSS or Atom feed"
    }
}

/// Reads RSS 2.0 and Atom. An entry's torrent is, in this order: a
/// `torrent:magnetURI`, an enclosure or link of type application/x-bittorrent,
/// any magnet link, then any link to a .torrent file.
public enum FeedParser {
    public static func parse(_ data: Data) throws -> ParsedFeed {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.isFeed else { throw FeedError.notAFeed }
        return ParsedFeed(title: delegate.feedTitle.trimmingCharacters(in: .whitespacesAndNewlines), items: delegate.items)
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var isFeed = false
        var feedTitle = ""
        var items: [FeedItem] = []

        private var inItem = false
        private var text = ""
        private var title = ""
        private var guid = ""
        private var magnetURI = ""
        /// Every link of the entry, with its type when it has one.
        private var links: [(url: String, type: String)] = []

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            let name = elementName.lowercased()
            text = ""
            switch name {
            case "rss", "feed", "rdf:rdf":
                isFeed = true
            case "item", "entry":
                inItem = true
                title = ""
                guid = ""
                magnetURI = ""
                links = []
            case "enclosure" where inItem:
                if let url = attributes["url"] { links.append((url, attributes["type"] ?? "")) }
            case "link" where inItem:
                // Atom keeps the address in href; RSS has it as the text.
                if let href = attributes["href"] { links.append((href, attributes["type"] ?? "")) }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            text += String(decoding: CDATABlock, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            let name = elementName.lowercased()
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !inItem {
                if name == "title", feedTitle.isEmpty { feedTitle = value }
                return
            }
            switch name {
            case "title": title = value
            case "guid", "id": guid = value
            case "link" where !value.isEmpty: links.append((value, ""))
            case _ where name.hasSuffix("magneturi"): magnetURI = value
            case "item", "entry":
                inItem = false
                let link = torrentLink()
                let id = guid.isEmpty ? (links.first?.url ?? link ?? title) : guid
                if !id.isEmpty { items.append(FeedItem(id: id, title: title.isEmpty ? id : title, torrentLink: link)) }
            default:
                break
            }
            text = ""
        }

        private func torrentLink() -> String? {
            if magnetURI.lowercased().hasPrefix("magnet:") { return magnetURI }
            if let typed = links.first(where: { $0.type.lowercased() == "application/x-bittorrent" }) { return typed.url }
            if let magnet = links.first(where: { $0.url.lowercased().hasPrefix("magnet:") }) { return magnet.url }
            return links.first { URL(string: $0.url)?.pathExtension.lowercased() == "torrent" }?.url
        }
    }
}
