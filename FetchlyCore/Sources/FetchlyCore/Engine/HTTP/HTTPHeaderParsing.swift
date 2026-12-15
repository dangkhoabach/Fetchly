import Foundation

/// `Content-Range: bytes 0-0/12345`, the part of a ranged reply that says
/// which bytes came back and how big the whole file is.
struct ContentRange: Equatable, Sendable {
    /// Inclusive; nil for `bytes */12345`, the shape of a 416 reply.
    var start: Int64?
    var end: Int64?
    /// Nil when the server writes `*` because it doesn't know.
    var total: Int64?

    init(start: Int64?, end: Int64?, total: Int64?) {
        self.start = start
        self.end = end
        self.total = total
    }

    init?(_ header: String?) {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes") else { return nil }
        let spec = trimmed.dropFirst("bytes".count).trimmingCharacters(in: .whitespaces)
        let halves = spec.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        let totalText = halves[1].trimmingCharacters(in: .whitespaces)
        total = totalText == "*" ? nil : Int64(totalText)
        if totalText != "*", total == nil { return nil }
        let rangeText = halves[0].trimmingCharacters(in: .whitespaces)
        if rangeText == "*" {
            start = nil
            end = nil
        } else {
            let bounds = rangeText.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard bounds.count == 2, let first = Int64(bounds[0]), let last = Int64(bounds[1]), first <= last else { return nil }
            start = first
            end = last
        }
    }
}

enum HTTPHeaderParsing {
    /// `Retry-After` as seconds or as an HTTP date; nil when absent or
    /// unreadable. A date in the past means "now".
    static func retryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
        if let seconds = TimeInterval(header), seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: header) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    /// The file name a `Content-Disposition` header asks for. `filename*`
    /// (RFC 5987, percent-encoded with a charset) wins over `filename`,
    /// as RFC 6266 says. Returns the raw name; cleaning it is the caller's job.
    static func dispositionFilename(_ header: String?) -> String? {
        guard let header else { return nil }
        var plain: String?
        var extended: String?
        for parameter in splitParameters(header).dropFirst() {
            guard let equals = parameter.firstIndex(of: "=") else { continue }
            let key = parameter[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = parameter[parameter.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "filename*":
                extended = decodeExtendedValue(value)
            case "filename":
                plain = rereadAsUTF8(unquote(value))
            default:
                continue
            }
        }
        return [extended, plain].compactMap { $0 }.first { !$0.isEmpty }
    }

    /// A header arrives with each byte read as one Latin-1 character, so a
    /// name sent as plain UTF-8 comes out garbled. This reads those bytes as
    /// the UTF-8 they are; a name that is not valid UTF-8 is kept as it came.
    private static func rereadAsUTF8(_ value: String) -> String {
        guard value.unicodeScalars.contains(where: { $0.value >= 0x80 }),
              let bytes = value.data(using: .isoLatin1),
              let name = String(data: bytes, encoding: .utf8)
        else { return value }
        return name
    }

    /// Splits on semicolons that are outside quotes.
    private static func splitParameters(_ header: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for character in header {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            switch character {
            case "\\" where inQuotes:
                current.append(character)
                escaped = true
            case "\"":
                inQuotes.toggle()
                current.append(character)
            case ";" where !inQuotes:
                parts.append(current)
                current = ""
            default:
                current.append(character)
            }
        }
        parts.append(current)
        return parts
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return value }
        var result = ""
        var escaped = false
        for character in value.dropFirst().dropLast() {
            if escaped {
                result.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        return result
    }

    /// `UTF-8''na%C3%AFve.txt` → `naïve.txt`. ISO-8859-1 is the only other
    /// charset RFC 5987 requires.
    private static func decodeExtendedValue(_ value: String) -> String? {
        let pieces = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard pieces.count == 3 else { return nil }
        let charset = pieces[0].lowercased()
        let encoded = String(pieces[2])
        var bytes: [UInt8] = []
        var index = encoded.startIndex
        while index < encoded.endIndex {
            let character = encoded[index]
            if character == "%",
               let high = encoded.index(index, offsetBy: 1, limitedBy: encoded.endIndex),
               let low = encoded.index(index, offsetBy: 2, limitedBy: encoded.endIndex),
               low < encoded.endIndex,
               let byte = UInt8(String(encoded[high...low]), radix: 16) {
                bytes.append(byte)
                index = encoded.index(index, offsetBy: 3)
            } else {
                bytes.append(contentsOf: Array(String(character).utf8))
                index = encoded.index(after: index)
            }
        }
        switch charset {
        case "utf-8": return String(bytes: bytes, encoding: .utf8)
        case "iso-8859-1": return String(bytes: bytes, encoding: .isoLatin1)
        default: return nil
        }
    }
}
