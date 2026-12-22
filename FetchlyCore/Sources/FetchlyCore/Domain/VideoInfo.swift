import Foundation

/// Subset of yt-dlp's `-j` (dump-json) output actually used — mirrors
/// `models.rs::YtDlpInfo`/`YtDlpFormat` field-for-field.
struct YtDlpInfo: Decodable {
    let id: String
    let title: String
    let thumbnail: String?
    let duration: Double?
    let uploader: String?
    let formats: [YtDlpFormat]?
    let chapters: YtDlpChapterList?
    let subtitles: YtDlpSubtitleList?
}

/// Only the languages, for the same reason as `YtDlpChapterList` below.
struct YtDlpSubtitleList: Decodable {
    let languages: [String]

    private struct Language: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let keys = (try? decoder.container(keyedBy: Language.self))?.allKeys ?? []
        // The chat of a live stream is listed as a language.
        self.languages = keys.map(\.stringValue).filter { $0 != "live_chat" }.sorted()
    }
}

/// Only how many chapters there are is ever used, so this reads the array's
/// length without decoding the elements at all — and deliberately cannot
/// throw. Chapter data is the one field here that varies wildly between
/// extractors, and a surprise shape must not fail an otherwise perfectly
/// good fetch; it degrades to "no chapters" instead.
struct YtDlpChapterList: Decodable {
    let count: Int

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.unkeyedContainer() else {
            self.count = 0
            return
        }
        self.count = container.count ?? 0
    }
}

struct YtDlpFormat: Decodable {
    let formatId: String
    let ext: String?
    let height: Int?
    let fps: Double?
    let vcodec: String?
    let acodec: String?
    let filesize: Int64?
    let filesizeApprox: Int64?
    let tbr: Double?
    let formatNote: String?

    enum CodingKeys: String, CodingKey {
        case formatId = "format_id"
        case ext, height, fps, vcodec, acodec, filesize
        case filesizeApprox = "filesize_approx"
        case tbr
        case formatNote = "format_note"
    }
}

public struct VideoFormat: Sendable, Equatable, Identifiable {
    public var id: String { formatId }
    public let formatId: String
    public let ext: String
    public let height: Int?
    public let fps: Double?
    public let vcodec: String
    public let acodec: String
    public let hasVideo: Bool
    public let hasAudio: Bool
    public let filesize: Int64?
    public let tbr: Double?
    public let formatNote: String?

    /// Extensions of a photo post's formats, which have no tracks at all.
    private static let pictureExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "avif"]

    init(_ format: YtDlpFormat) {
        self.formatId = format.formatId
        self.ext = format.ext ?? ""
        self.height = format.height
        self.fps = format.fps
        // yt-dlp writes "none" for a missing track and leaves the codec out
        // when it doesn't know. An unknown one is taken as there, as yt-dlp's
        // own "best" does, except in a picture. An unknown codec reads as "".
        let isPicture = Self.pictureExtensions.contains(ext.lowercased())
        self.hasVideo = format.vcodec.map { $0 != "none" } ?? !isPicture
        self.hasAudio = format.acodec.map { $0 != "none" } ?? !isPicture
        self.vcodec = format.vcodec ?? ""
        self.acodec = format.acodec ?? ""
        self.filesize = format.filesize ?? format.filesizeApprox
        self.tbr = format.tbr
        self.formatNote = format.formatNote
    }
}

public struct VideoInfo: Sendable, Equatable {
    public let id: String
    public let title: String
    public let thumbnail: String?
    public let duration: Double?
    /// The channel or person, when the site names one.
    public let uploader: String?
    public let formats: [VideoFormat]
    /// Drives whether splitting by chapter is offered at all — asking for it
    /// on a video with none produces no extra files.
    public let chapterCount: Int
    /// Codes of the subtitles people wrote; not the automatic ones.
    public let subtitleLanguages: [String]

    init(_ info: YtDlpInfo) {
        self.id = info.id
        self.title = info.title
        self.thumbnail = info.thumbnail
        self.duration = info.duration
        self.uploader = info.uploader
        self.formats = (info.formats ?? []).map(VideoFormat.init)
        self.chapterCount = info.chapters?.count ?? 0
        self.subtitleLanguages = info.subtitles?.languages ?? []
    }
}
