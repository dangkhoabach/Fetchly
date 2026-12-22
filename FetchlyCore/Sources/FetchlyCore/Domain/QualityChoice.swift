import Foundation

/// One of the few choices offered for a video in place of its whole format
/// list: a picture size at its best format, or the sound alone.
public struct QualityChoice: Identifiable, Equatable, Sendable {
    public let format: VideoFormat
    /// With the sound that is merged in, when the site says how big they are.
    public let size: Int64?
    /// The largest picture, when there is a smaller one to compare it with.
    public let isBest: Bool

    public var id: String { format.formatId }
    public var isAudio: Bool { !format.hasVideo }
    /// H.264 with AAC sound plays on every device, browser and television made
    /// since 2010. With other sound a television may stay silent.
    public let playsAnywhere: Bool
    /// "4K", "1080p"; nil when the site doesn't say how large the picture is.
    public var pictureName: String? {
        switch format.height {
        case 4320?: "8K"
        case 2160?: "4K"
        case let height?: "\(height)p"
        case nil: nil
        }
    }
}

extension VideoFormat {
    var isH264: Bool { hasVideo && (vcodec.hasPrefix("avc") || vcodec.hasPrefix("h264")) }
    var hasAAC: Bool { hasAudio && (acodec.hasPrefix("mp4a") || acodec.hasPrefix("aac")) }
}

extension VideoInfo {
    /// How many choices the Add sheet has room for.
    public static let maxQualityChoices = 4

    /// At most four: the largest picture sizes, each at its best format, then
    /// the best sound on its own. Empty for a photo post, which has neither.
    public var qualityChoices: [QualityChoice] {
        let sound = Self.bestSound(sounds)
        let bySize = Dictionary(grouping: formats.filter(\.hasVideo)) { $0.height ?? 0 }
        let heights = bySize.keys.sorted(by: >).prefix(Self.maxQualityChoices - (sound == nil ? 0 : 1))
        var choices = heights.compactMap { height -> QualityChoice? in
            guard let format = bySize[height].flatMap(Self.best) else { return nil }
            let merged = self.sound(for: format)
            return QualityChoice(
                format: format, size: Self.size(of: format, with: merged), isBest: height == heights.first && heights.count > 1,
                playsAnywhere: format.isH264 && (merged ?? format).hasAAC
            )
        }
        if let sound { choices.append(QualityChoice(format: sound, size: sound.filesize, isBest: false, playsAnywhere: false)) }
        return choices
    }

    /// Among formats of one picture size: the smoothest, then up to 1080p the
    /// one that plays anywhere, then the last, as yt-dlp lists them from
    /// worst to best. Larger pictures mostly have no H.264.
    private static func best(_ formats: [VideoFormat]) -> VideoFormat? {
        formats.enumerated().max { lhs, rhs in
            func rank(_ item: (offset: Int, element: VideoFormat)) -> (Int, Int, Int) {
                let format = item.element
                let compatible = (format.height ?? 0) <= 1080 && format.isH264
                return (Int((format.fps ?? 0).rounded()), compatible ? 1 : 0, item.offset)
            }
            return rank(lhs) < rank(rhs)
        }?.element
    }

    private var sounds: [VideoFormat] { formats.filter { $0.hasAudio && !$0.hasVideo } }

    private static func bestSound(_ sounds: [VideoFormat]) -> VideoFormat? { sounds.max { ($0.tbr ?? 0) < ($1.tbr ?? 0) } }

    /// The sound merged into a picture that has none: for H.264 the best AAC,
    /// so the file plays wherever the picture does, else the best of all.
    private func sound(for format: VideoFormat) -> VideoFormat? {
        guard format.hasVideo, !format.hasAudio else { return nil }
        return (format.isH264 ? Self.bestSound(sounds.filter(\.hasAAC)) : nil) ?? Self.bestSound(sounds)
    }

    /// What yt-dlp is asked for to download a format, with its sound. Which
    /// AAC or which sound is left to yt-dlp, as it knows the languages.
    public func formatSelector(for format: VideoFormat) -> String {
        let id = format.formatId
        guard format.hasVideo, !format.hasAudio else { return id }
        let any = "\(id)+bestaudio/best"
        guard format.isH264, sounds.contains(where: \.hasAAC) else { return any }
        return "\(id)+bestaudio[acodec^=mp4a]/\(id)+bestaudio[acodec^=aac]/" + any
    }

    /// What a format takes on disk: a picture without sound gets `sound`.
    private static func size(of format: VideoFormat, with sound: VideoFormat?) -> Int64? {
        guard let picture = format.filesize else { return nil }
        guard !format.hasAudio, let sound else { return picture }
        return sound.filesize.map { picture + $0 }
    }

    /// What downloading the format with this id takes, by the same rule.
    public func downloadSize(formatId: String) -> Int64? {
        guard let format = formats.first(where: { $0.formatId == formatId }) else { return nil }
        guard format.hasVideo else { return format.filesize }
        return Self.size(of: format, with: sound(for: format))
    }

    /// The video's subtitle languages among those wanted, a list as yt-dlp
    /// takes it: codes or patterns with commas between, "-" leaving one out.
    public func subtitles(matching wanted: String) -> [String] {
        var found: [String] = []
        for part in wanted.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            let leavesOut = part.hasPrefix("-")
            let code = leavesOut ? String(part.dropFirst()) : part
            let pattern = code == "all" ? ".*" : code
            let matches = subtitleLanguages.filter { $0.range(of: "^(?:\(pattern))$", options: .regularExpression) != nil }
            if leavesOut {
                found.removeAll(where: matches.contains)
            } else {
                found += matches.filter { !found.contains($0) }
            }
        }
        return found
    }
}
