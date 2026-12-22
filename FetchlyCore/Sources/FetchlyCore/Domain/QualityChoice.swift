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
    /// H.264 plays on every device, browser and television made since 2010.
    public var playsAnywhere: Bool { format.isH264 }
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
}

extension VideoInfo {
    /// How many choices the Add sheet has room for.
    public static let maxQualityChoices = 4

    /// At most four: the largest picture sizes, each at its best format, then
    /// the best sound on its own. Empty for a photo post, which has neither.
    public var qualityChoices: [QualityChoice] {
        let sound = formats.filter { $0.hasAudio && !$0.hasVideo }.max { ($0.tbr ?? 0) < ($1.tbr ?? 0) }
        let bySize = Dictionary(grouping: formats.filter(\.hasVideo)) { $0.height ?? 0 }
        let heights = bySize.keys.sorted(by: >).prefix(Self.maxQualityChoices - (sound == nil ? 0 : 1))
        var choices = heights.compactMap { height -> QualityChoice? in
            guard let format = bySize[height].flatMap(Self.best) else { return nil }
            return QualityChoice(
                format: format, size: Self.size(of: format, with: sound), isBest: height == heights.first && heights.count > 1
            )
        }
        if let sound { choices.append(QualityChoice(format: sound, size: sound.filesize, isBest: false)) }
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
        let sound = formats.filter { $0.hasAudio && !$0.hasVideo }.max { ($0.tbr ?? 0) < ($1.tbr ?? 0) }
        return Self.size(of: format, with: sound)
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
