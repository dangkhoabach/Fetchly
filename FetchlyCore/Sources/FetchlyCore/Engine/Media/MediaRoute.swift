import Foundation

/// One format the HTTP engine fetches for yt-dlp, under the exact name
/// yt-dlp looks for before it would download the format itself.
struct MediaPart: Codable, Sendable, Equatable {
    var formatId: String
    var url: String
    var headers: [String: String]
    /// yt-dlp's `http_chunk_size`: the largest range to ask for at once.
    /// YouTube slows down longer requests.
    var chunkSize: Int64?
    /// The intermediate file, absolute.
    var path: String
    /// The size yt-dlp reported, when it knows it exactly.
    var expectedSize: Int64?
}

/// What resolving decided for a media download that the HTTP engine can
/// fetch. Kept in the work folder, so a resume takes the same way.
struct MediaPlan: Codable, Sendable, Equatable {
    /// What yt-dlp resolved the selector to, such as "398+251": the
    /// finishing run asks for exactly these formats.
    var formatId: String
    var parts: [MediaPart]
}

/// Decides, from yt-dlp's resolved info (`-J`), whether the HTTP engine can
/// fetch the formats itself. Only plain HTTP(S) files qualify; HLS, DASH
/// fragments, live streams and anything needing cookies or a special
/// downloader stay with yt-dlp.
enum MediaRoute: Equatable {
    case http(MediaPlan)
    case ytdlp(reason: String)

    static func decide(info: [String: Any]) -> MediaRoute {
        if info["is_live"] as? Bool == true || ["is_live", "is_upcoming", "post_live"].contains(info["live_status"] as? String) {
            return .ytdlp(reason: "live stream")
        }
        guard let download = (info["requested_downloads"] as? [[String: Any]])?.first,
              let fullPath = download["filename"] as? String ?? download["_filename"] as? String, !fullPath.isEmpty,
              let formatId = info["format_id"] as? String ?? download["format_id"] as? String
        else { return .ytdlp(reason: "no file name in the resolved info") }

        let merged = info["requested_formats"] as? [[String: Any]] ?? download["requested_formats"] as? [[String: Any]]
        let formats = merged ?? [info]
        let mergedExt = info["ext"] as? String ?? ""
        var parts: [MediaPart] = []
        for format in formats {
            let id = format["format_id"] as? String ?? formatId
            guard let proto = format["protocol"] as? String, proto == "http" || proto == "https" else {
                return .ytdlp(reason: "format \(id) uses \(format["protocol"] as? String ?? "an unknown protocol")")
            }
            guard let url = format["url"] as? String, !url.isEmpty else {
                return .ytdlp(reason: "format \(id) has no URL")
            }
            if format["fragments"] != nil {
                return .ytdlp(reason: "format \(id) comes in fragments")
            }
            if let cookies = format["cookies"] as? String, !cookies.isEmpty {
                return .ytdlp(reason: "format \(id) needs cookies")
            }
            let options = format["downloader_options"] as? [String: Any] ?? [:]
            if let other = options.keys.first(where: { $0 != "http_chunk_size" }) {
                return .ytdlp(reason: "format \(id) asks for downloader option \(other)")
            }
            let ext = format["ext"] as? String ?? mergedExt
            let path = merged == nil
                ? fullPath
                : partFileName(fullPath: fullPath, mergedExt: mergedExt, formatId: id, formatExt: ext)
            parts.append(MediaPart(
                formatId: id, url: url,
                headers: (format["http_headers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String },
                chunkSize: (options["http_chunk_size"] as? NSNumber)?.int64Value,
                path: path,
                expectedSize: (format["filesize"] as? NSNumber)?.int64Value
            ))
        }
        guard !parts.isEmpty, Set(parts.map(\.path)).count == parts.count else {
            return .ytdlp(reason: "the formats would share a file name")
        }
        return .http(MediaPlan(formatId: formatId, parts: parts))
    }

    /// The name yt-dlp gives one format of a merge, exactly as its
    /// `prepend_extension(correct_ext(temp_filename, ext), 'f<id>', ext)`:
    /// "Title.mp4" with format 251 in webm gives "Title.f251.webm".
    static func partFileName(fullPath: String, mergedExt: String, formatId: String, formatExt: String) -> String {
        let (root, ext) = splitext(fullPath)
        // correct_ext: the extension is dropped only when it is the merge's.
        let base = ext.dropFirst() == mergedExt[...] ? root : fullPath
        return "\(base).f\(formatId).\(formatExt)"
    }

    /// Python's `os.path.splitext`: the extension keeps its dot, and leading
    /// dots of the file name never start one (".hidden" has none).
    static func splitext(_ path: String) -> (root: String, ext: String) {
        let scalars = Array(path.unicodeScalars)
        let slash = scalars.lastIndex(of: "/") ?? -1
        guard let dot = scalars.lastIndex(of: "."), dot > slash else { return (path, "") }
        var index = slash + 1
        while index < dot {
            if scalars[index] != "." {
                return (String(String.UnicodeScalarView(scalars[..<dot])), String(String.UnicodeScalarView(scalars[dot...])))
            }
            index += 1
        }
        return (path, "")
    }

    /// A rate in yt-dlp's `--limit-rate` form ("50K", "4.2M"), with its
    /// powers of 1024, in bytes per second.
    static func parseRate(_ text: String?) -> Int64? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let units: [Character] = ["b", "k", "m", "g", "t"]
        var number = Substring(text)
        var power = 0
        if let last = number.last, let unit = units.firstIndex(of: Character(last.lowercased())) {
            power = unit
            number = number.dropLast()
        }
        guard let value = Double(number), value > 0 else { return nil }
        return Int64((value * pow(1024, Double(power))).rounded())
    }
}
