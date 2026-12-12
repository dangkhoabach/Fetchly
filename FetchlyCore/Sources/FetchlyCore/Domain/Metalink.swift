import Foundation

/// A Metalink file (RFC 5854, and the older 3.0 format): files, each with
/// the addresses it can be downloaded from, its size and its hashes.
public enum Metalink {
    public struct File: Equatable, Sendable {
        /// Safe as a file name: no folders.
        public var name: String
        public var size: Int64?
        /// The strongest hash listed.
        public var checksum: Checksum?
        /// HTTP(S) and FTP(S) addresses, the preferred first.
        public var urls: [String]
    }

    /// Whether a link names a Metalink by its extension or its type.
    public static func isMetalink(path: String, contentType: String?) -> Bool {
        let type = contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        if type == "application/metalink4+xml" || type == "application/metalink+xml" { return true }
        let lowered = path.lowercased()
        return lowered.hasSuffix(".meta4") || lowered.hasSuffix(".metalink")
    }

    /// The files that have at least one address Fetchly can download from.
    public static func parse(_ data: Data) throws -> [File] {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.isMetalink else { throw MetalinkError.notMetalink }
        let files = delegate.files.compactMap { $0.file() }
        guard !files.isEmpty else { throw MetalinkError.noFiles }
        return files
    }

    public enum MetalinkError: Error, LocalizedError, Equatable {
        case notMetalink
        case noFiles

        public var errorDescription: String? {
            switch self {
            case .notMetalink: "This is not a Metalink file."
            case .noFiles: "The Metalink lists no file with an HTTP or FTP address."
            }
        }
    }

    private struct Draft {
        var name = ""
        var size: Int64?
        var hashes: [Checksum.Algorithm: String] = [:]
        /// With their rank: lower goes first.
        var urls: [(url: String, rank: Int)] = []

        func file() -> File? {
            let schemes: Set = ["http", "https", "ftp", "ftps"]
            let usable = urls.enumerated()
                .filter { schemes.contains(URL(string: $0.element.url)?.scheme?.lowercased() ?? "") }
                .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
                .map(\.element.url)
            guard !usable.isEmpty else { return nil }
            var seen = Set<String>()
            let leaf = (name as NSString).lastPathComponent
            let safe = FilenameResolver.sanitize(leaf)
            let checksum = [Checksum.Algorithm.sha512, .sha256, .sha1, .md5].lazy
                .compactMap { algorithm in hashes[algorithm].flatMap { Checksum("\(algorithm.rawValue):\($0)") } }
                .first
            return File(
                name: safe.isEmpty || safe == "." || safe == ".." ? "download" : safe, size: size, checksum: checksum,
                urls: usable.filter { seen.insert($0).inserted }
            )
        }
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var isMetalink = false
        var files: [Draft] = []
        private var current: Draft?
        private var text = ""
        private var hashType: Checksum.Algorithm?
        private var urlRank = 0
        /// Inside a piece list, whose hashes are of pieces, not the file.
        private var inPieces = false

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            text = ""
            switch elementName.lowercased() {
            case "metalink":
                isMetalink = true
            case "file":
                current = Draft(name: attributes["name"] ?? "")
            case "pieces":
                inPieces = true
            case "hash":
                hashType = Self.algorithm(attributes["type"])
            case "url":
                // 4.0: priority 1 is best. 3.0: preference 100 is best.
                if let priority = attributes["priority"].flatMap(Int.init) {
                    urlRank = priority
                } else if let preference = attributes["preference"].flatMap(Int.init) {
                    urlRank = 1000 - preference
                } else {
                    urlRank = 999_999
                }
                // 3.0 names the kind of address; only plain downloads count.
                if let type = attributes["type"]?.lowercased(), !["http", "https", "ftp", "ftps"].contains(type) {
                    urlRank = -1
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch elementName.lowercased() {
            case "file":
                if let current { files.append(current) }
                current = nil
            case "pieces":
                inPieces = false
            case "size":
                current?.size = Int64(value)
            case "hash":
                if !inPieces, let hashType, !value.isEmpty { current?.hashes[hashType] = value.lowercased() }
                hashType = nil
            case "url":
                if urlRank >= 0, !value.isEmpty { current?.urls.append((value, urlRank)) }
            default:
                break
            }
            text = ""
        }

        private static func algorithm(_ type: String?) -> Checksum.Algorithm? {
            switch type?.lowercased().replacingOccurrences(of: "-", with: "") {
            case "sha512": .sha512
            case "sha256": .sha256
            case "sha1": .sha1
            case "md5": .md5
            default: nil
            }
        }
    }
}
