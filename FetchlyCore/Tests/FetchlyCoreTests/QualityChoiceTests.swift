import Foundation
import Testing
@testable import FetchlyCore

struct QualityChoiceTests {
    private func info(_ formats: String, extra: String = "") throws -> VideoInfo {
        let json = "{\"id\": \"x\", \"title\": \"t\"\(extra), \"formats\": [\(formats)]}"
        return VideoInfo(try JSONDecoder().decode(YtDlpInfo.self, from: Data(json.utf8)))
    }

    private let sound = """
        {"format_id": "139", "ext": "m4a", "vcodec": "none", "acodec": "mp4a", "tbr": 48, "filesize": 5},
        {"format_id": "140", "ext": "m4a", "vcodec": "none", "acodec": "mp4a", "tbr": 129, "filesize": 10}
        """

    /// The shape of a YouTube video: several codecs for each picture size.
    @Test func aLongListBecomesThreePicturesAndTheSound() throws {
        let video = try info(sound + """
            , {"format_id": "134", "ext": "mp4", "height": 360, "fps": 30, "vcodec": "avc1.4d", "acodec": "none", "filesize": 50},
            {"format_id": "298", "ext": "mp4", "height": 720, "fps": 60, "vcodec": "avc1.4d", "acodec": "none", "filesize": 100},
            {"format_id": "299", "ext": "mp4", "height": 1080, "fps": 60, "vcodec": "avc1.64", "acodec": "none", "filesize": 226},
            {"format_id": "303", "ext": "webm", "height": 1080, "fps": 60, "vcodec": "vp9", "acodec": "none", "filesize": 200},
            {"format_id": "399", "ext": "mp4", "height": 1080, "fps": 60, "vcodec": "av01.0", "acodec": "none", "filesize": 150},
            {"format_id": "308", "ext": "webm", "height": 1440, "fps": 60, "vcodec": "vp9", "acodec": "none", "filesize": 600},
            {"format_id": "400", "ext": "mp4", "height": 1440, "fps": 60, "vcodec": "av01.0", "acodec": "none", "filesize": 488},
            {"format_id": "315", "ext": "webm", "height": 2160, "fps": 60, "vcodec": "vp9", "acodec": "none", "filesize": 1500}
            """)
        let choices = video.qualityChoices
        #expect(choices.map(\.id) == ["315", "400", "299", "140"])
        #expect(choices.map(\.pictureName) == ["4K", "1440p", "1080p", nil])
        #expect(choices.map(\.isBest) == [true, false, false, false])
        #expect(choices.map(\.playsAnywhere) == [false, false, true, false])
        #expect(choices.map(\.isAudio) == [false, false, false, true])
        // Each picture with the sound merged in.
        #expect(choices.map(\.size) == [1510, 498, 236, 10])
        #expect(video.downloadSize(formatId: "303") == 210)
        #expect(video.downloadSize(formatId: "139") == 5)
        #expect(video.downloadSize(formatId: "gone") == nil)
    }

    private let opus = """
        {"format_id": "251", "ext": "webm", "vcodec": "none", "acodec": "opus", "tbr": 140, "filesize": 12}
        """
    private let h264 = """
        {"format_id": "299", "ext": "mp4", "height": 1080, "vcodec": "avc1.64", "acodec": "none", "filesize": 200}
        """
    private let vp9 = """
        {"format_id": "315", "ext": "webm", "height": 2160, "vcodec": "vp9", "acodec": "none", "filesize": 900}
        """

    /// Opus is the better sound, but many televisions can't play it.
    @Test func h264GetsAACSound() throws {
        let video = try info([sound, opus, h264, vp9].joined(separator: ","))
        let choices = video.qualityChoices
        #expect(choices.map(\.id) == ["315", "299", "251"])
        #expect(choices.map(\.playsAnywhere) == [false, true, false])
        #expect(choices.map(\.size) == [912, 210, 12])
        #expect(video.downloadSize(formatId: "299") == 210)
        #expect(choices.map { video.formatSelector(for: $0.format) } == [
            "315+bestaudio/best",
            "299+bestaudio[acodec^=mp4a]/299+bestaudio[acodec^=aac]/299+bestaudio/best",
            "251",
        ])
    }

    /// The best sound there is, and no promise about where it plays.
    @Test func withoutAACTheBestSoundIsTaken() throws {
        let video = try info([opus, h264].joined(separator: ","))
        #expect(video.qualityChoices.map(\.playsAnywhere) == [false, false])
        #expect(video.qualityChoices[0].size == 212)
        #expect(video.formatSelector(for: video.qualityChoices[0].format) == "299+bestaudio/best")
    }

    @Test func aFilesOwnSoundIsKept() throws {
        let video = try info(sound + """
            , {"format_id": "18", "ext": "mp4", "height": 360, "vcodec": "avc1", "acodec": "mp4a.40.2"},
            {"format_id": "h", "ext": "mp4", "height": 720, "vcodec": "avc1", "acodec": "opus"}
            """)
        #expect(video.qualityChoices.map(\.playsAnywhere) == [false, true, false])
        #expect(video.qualityChoices.map { video.formatSelector(for: $0.format) } == ["h", "18", "140"])
    }

    @Test func aSmootherPictureComesBeforeACompatibleOne() throws {
        let video = try info("""
            {"format_id": "a", "ext": "webm", "height": 1080, "fps": 59.94, "vcodec": "vp9", "acodec": "none"},
            {"format_id": "b", "ext": "mp4", "height": 1080, "fps": 30, "vcodec": "avc1", "acodec": "none"}
            """)
        #expect(video.qualityChoices.map(\.id) == ["a"])
        #expect(video.qualityChoices[0].isBest == false, "nothing smaller to compare it with")
        #expect(video.qualityChoices[0].size == nil)
    }

    /// Files with their own sound and no sound track apart, as on many sites.
    @Test func withoutASoundTrackThereAreFourPictures() throws {
        let video = try info([240, 360, 480, 720, 1080].map {
            "{\"format_id\": \"\($0)\", \"ext\": \"mp4\", \"height\": \($0), \"vcodec\": \"avc1\", \"acodec\": \"mp4a\", \"filesize\": \($0)}"
        }.joined(separator: ","))
        #expect(video.qualityChoices.map(\.id) == ["1080", "720", "480", "360"])
        #expect(video.qualityChoices.map(\.size) == [1080, 720, 480, 360])
    }

    @Test func soundAloneIsOneChoice() throws {
        #expect(try info(sound).qualityChoices.map(\.id) == ["140"])
    }

    @Test func aPictureWithoutASizeStillCounts() throws {
        let video = try info("{\"format_id\": \"hd\", \"ext\": \"mp4\"}")
        #expect(video.qualityChoices.map(\.id) == ["hd"])
        #expect(video.qualityChoices[0].pictureName == nil)
    }

    @Test func aPhotoPostHasNone() throws {
        #expect(try info("{\"format_id\": \"p\", \"ext\": \"jpg\", \"height\": 1080}").qualityChoices.isEmpty)
    }

    @Test func subtitlesAndUploaderAreRead() throws {
        let video = try info(sound, extra: """
            , "uploader": "A studio", "subtitles": {"en": [{"ext": "vtt"}], "vi": [], "pt-BR": [], "live_chat": []}
            """)
        #expect(video.uploader == "A studio")
        #expect(video.subtitleLanguages == ["en", "pt-BR", "vi"])
        #expect(video.subtitles(matching: "vi, en") == ["vi", "en"])
        #expect(video.subtitles(matching: "pt.*,fr") == ["pt-BR"])
        #expect(video.subtitles(matching: "all,-en") == ["pt-BR", "vi"])
        #expect(video.subtitles(matching: "") == [])
    }

    /// A shape not seen before must not fail the fetch.
    @Test func oddSubtitlesReadAsNone() throws {
        #expect(try info(sound, extra: ", \"subtitles\": [1, 2]").subtitleLanguages == [])
        #expect(try info(sound, extra: ", \"subtitles\": null").subtitleLanguages == [])
        #expect(try info(sound).subtitleLanguages == [])
    }
}
