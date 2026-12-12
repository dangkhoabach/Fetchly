import Foundation

/// What the browser extension asks of the app, through the native host.
/// Each message is JSON with a protocol version `v` and a `type`; anything
/// else, or a field that doesn't check out, makes the whole message invalid.
public enum BrowserCommand: Equatable, Sendable {
    /// Is the app there, and which version.
    case hello
    /// A download the browser started and paused, for the app to take over.
    /// The app takes it only before `deadline`: after that the extension has
    /// already given it back to the browser.
    case capture(BrowserCapture)
    /// Links the user chose to send, opened in New Download.
    case open(urls: [String], referrer: String?)
    /// The latest downloads, for the extension's popup.
    case recent
    case pause(id: Int64)
    case resume(id: Int64)
}

public struct BrowserCapture: Equatable, Sendable {
    public var url: String
    public var referrer: String?
    public var fileName: String?
    public var size: Int64?
    public var mimeType: String?
    /// The browser's Cookie header for `url`.
    public var cookies: String?
    public var userAgent: String?
    public var deadline: Date

    /// The headers the server would have seen from the browser.
    public var headers: [String: String] {
        var headers: [String: String] = [:]
        headers["Cookie"] = cookies
        headers["User-Agent"] = userAgent
        return headers
    }
}

/// The app's answer to one command.
public struct BrowserReply: Encodable, Equatable, Sendable {
    public struct Item: Encodable, Equatable, Sendable {
        public var id: Int64
        public var title: String
        /// queued, downloading, paused, finishing, completed, error, canceled.
        public var status: String
        public var percent: Double?
        /// As the app shows it, such as "1.20MiB/s".
        public var speed: String?

        public init(id: Int64, title: String, status: String, percent: Double? = nil, speed: String? = nil) {
            self.id = id
            self.title = title
            self.status = status
            self.percent = percent
            self.speed = speed
        }
    }

    public enum Failure: String, Encodable, Sendable {
        /// Not a message of this protocol version, or a field is wrong.
        case invalid
        /// The extension has already given the download back to the browser.
        case late
        /// The app couldn't do it; `message` says why.
        case failed
    }

    public var v = BrowserProtocol.version
    public var ok: Bool
    public var error: Failure?
    public var message: String?
    public var app: String?
    public var version: String?
    public var items: [Item]?

    public static let ok = BrowserReply(ok: true)

    public static func failure(_ error: Failure, _ message: String? = nil) -> BrowserReply {
        BrowserReply(ok: false, error: error, message: message)
    }

    public static func hello(version: String) -> BrowserReply {
        BrowserReply(ok: true, app: "Fetchly", version: version)
    }

    public static func recent(_ items: [Item]) -> BrowserReply {
        BrowserReply(ok: true, items: items)
    }
}

public enum BrowserProtocol {
    public static let version = 1
    /// Messages are a few hundred bytes; a link list stays far below this.
    public static let maxMessageBytes = 1 << 20

    /// The command in a message, or nil when it isn't one.
    public static func command(from data: Data) -> BrowserCommand? {
        guard let message = try? JSONDecoder().decode(Message.self, from: data),
              message.v == version
        else { return nil }
        switch message.type {
        case "hello":
            return .hello
        case "recent":
            return .recent
        case "pause", "resume":
            guard let id = message.id else { return nil }
            return message.type == "pause" ? .pause(id: id) : .resume(id: id)
        case "open":
            let urls = (message.urls ?? []).compactMap(IncomingLinks.downloadLink)
            guard !urls.isEmpty, urls.count <= 1000 else { return nil }
            return .open(urls: urls, referrer: message.referrer.flatMap(IncomingLinks.webLink))
        case "capture":
            guard let url = message.url.flatMap(IncomingLinks.webLink), let deadline = message.deadline,
                  [message.cookies, message.userAgent, message.mime].allSatisfy(isHeaderValue)
            else { return nil }
            return .capture(BrowserCapture(
                url: url, referrer: message.referrer.flatMap(IncomingLinks.webLink),
                fileName: message.fileName.flatMap(fileName), size: message.size.flatMap { $0 > 0 ? $0 : nil },
                mimeType: message.mime, cookies: message.cookies.flatMap { $0.isEmpty ? nil : $0 },
                userAgent: message.userAgent.flatMap { $0.isEmpty ? nil : $0 },
                deadline: Date(timeIntervalSince1970: deadline / 1000)
            ))
        default:
            return nil
        }
    }

    public static func encode(_ reply: BrowserReply) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(reply)) ?? Data(#"{"v":1,"ok":false,"error":"failed"}"#.utf8)
    }

    /// A value that can go into a request header as it is: one line.
    private static func isHeaderValue(_ value: String?) -> Bool {
        guard let value else { return true }
        return value.utf8.count <= 16_384
            && !value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
    }

    /// The name part only: a browser's suggested name can be a whole path.
    private static func fileName(_ value: String) -> String? {
        let name = (value as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "." || name == ".." ? nil : name
    }

    private struct Message: Decodable {
        var v: Int
        var type: String
        var url: String?
        var urls: [String]?
        var referrer: String?
        var fileName: String?
        var size: Int64?
        var mime: String?
        var cookies: String?
        var userAgent: String?
        /// Milliseconds since 1970, as JavaScript counts time.
        var deadline: Double?
        var id: Int64?
    }
}

/// Native messaging framing: a 32-bit length in the machine's byte order,
/// then that many bytes of JSON. The host passes bytes through unchanged, so
/// the app reads and writes the same frames as the browser.
public enum BrowserFrames {
    public static func encode(_ payload: Data) -> Data {
        var length = UInt32(payload.count).littleEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(payload)
        return frame
    }

    /// Collects bytes as they arrive and hands out whole messages.
    public struct Reader {
        private var buffer = Data()

        public init() {}

        public enum Failure: Error { case tooLarge }

        public mutating func append(_ bytes: Data) throws -> [Data] {
            buffer.append(bytes)
            var messages: [Data] = []
            while buffer.count >= 4 {
                let length = buffer.prefix(4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
                guard length <= BrowserProtocol.maxMessageBytes else { throw Failure.tooLarge }
                guard buffer.count >= 4 + length else { break }
                messages.append(Data(buffer.dropFirst(4).prefix(length)))
                buffer = Data(buffer.dropFirst(4 + length))
            }
            return messages
        }
    }
}
