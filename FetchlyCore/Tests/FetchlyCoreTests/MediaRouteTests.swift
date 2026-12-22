import Foundation
import Testing
@testable import FetchlyCore

/// Which media downloads the HTTP engine takes, from yt-dlp's resolved info,
/// and the names it gives the formats. The fixtures follow the shape of
/// `yt-dlp -J` with made-up links.
struct MediaRouteTests {
    private static var headers: [String: Any] { ["User-Agent": "Mozilla/5.0", "Accept": "*/*"] }

    private static func format(_ id: String, ext: String, protocol proto: String = "https", size: Int? = 1000) -> [String: Any] {
        var format: [String: Any] = [
            "format_id": id, "ext": ext, "protocol": proto, "url": "https://media.example.com/\(id)",
            "http_headers": headers, "downloader_options": ["http_chunk_size": 10_485_760],
        ]
        if let size { format["filesize"] = size }
        return format
    }

    /// A video and an audio format that yt-dlp merges into an mp4.
    private static func merged(_ formats: [[String: Any]]? = nil) -> [String: Any] {
        [
            "format_id": "398+251", "ext": "mp4", "protocol": "https+https", "live_status": "not_live",
            "requested_formats": formats ?? [format("398", ext: "mp4"), format("251", ext: "webm")],
            "requested_downloads": [["filename": "/work/Clip. Part 1.mp4", "format_id": "398+251", "ext": "mp4"]],
        ]
    }

    /// One format that needs no merge: its link is on the info itself.
    private static func single() -> [String: Any] {
        var info = format("18", ext: "mp4")
        info["requested_downloads"] = [["filename": "/work/Clip.mp4", "format_id": "18", "ext": "mp4"]]
        return info
    }

    private func plan(_ info: [String: Any]) -> MediaPlan? {
        if case .http(let plan) = MediaRoute.decide(info: info) { return plan }
        Issue.record("expected the HTTP way, got \(MediaRoute.decide(info: info))")
        return nil
    }

    private func reason(_ info: [String: Any]) -> String? {
        if case .ytdlp(let reason) = MediaRoute.decide(info: info) { return reason }
        Issue.record("expected yt-dlp, got the HTTP way")
        return nil
    }

    @Test func mergedFormatsGetTheNamesYtdlpLooksFor() throws {
        let plan = try #require(self.plan(Self.merged()))
        #expect(plan.formatId == "398+251")
        #expect(plan.parts.map(\.path) == ["/work/Clip. Part 1.f398.mp4", "/work/Clip. Part 1.f251.webm"])
        #expect(plan.parts.map(\.formatId) == ["398", "251"])
        #expect(plan.parts.map(\.url) == ["https://media.example.com/398", "https://media.example.com/251"])
        #expect(plan.parts[0].headers == ["User-Agent": "Mozilla/5.0", "Accept": "*/*"])
        #expect(plan.parts[0].chunkSize == 10_485_760)
        #expect(plan.parts[0].expectedSize == 1000)
    }

    @Test func aSingleFormatIsWrittenUnderTheFinalName() throws {
        let plan = try #require(self.plan(Self.single()))
        #expect(plan.formatId == "18")
        #expect(plan.parts.count == 1)
        #expect(plan.parts[0].path == "/work/Clip.mp4")
    }

    @Test func aFormatWithoutAKnownSizeStillQualifies() throws {
        let plan = try #require(self.plan(Self.merged([Self.format("1", ext: "mp4", size: nil), Self.format("2", ext: "m4a")])))
        #expect(plan.parts[0].expectedSize == nil)
    }

    @Test func liveStreamsStayWithYtdlp() {
        var info = Self.merged()
        info["live_status"] = "is_live"
        #expect(reason(info) == "live stream")
        info["live_status"] = "post_live"
        #expect(reason(info) == "live stream")
        info["live_status"] = nil
        info["is_live"] = true
        #expect(reason(info) == "live stream")
    }

    @Test func streamsAndFragmentsStayWithYtdlp() {
        #expect(reason(Self.merged([Self.format("1", ext: "mp4", protocol: "m3u8_native"), Self.format("2", ext: "m4a")]))?
            .contains("m3u8_native") == true)
        #expect(reason(Self.merged([Self.format("1", ext: "mp4", protocol: "http_dash_segments"), Self.format("2", ext: "m4a")])) != nil)

        var fragmented = Self.format("1", ext: "mp4")
        fragmented["fragments"] = [["path": "seg-1"]]
        #expect(reason(Self.merged([fragmented, Self.format("2", ext: "m4a")]))?.contains("fragments") == true)
    }

    @Test func cookiesAndOtherDownloaderOptionsStayWithYtdlp() {
        var withCookies = Self.format("1", ext: "mp4")
        withCookies["cookies"] = "SID=1; Domain=.example.com"
        #expect(reason(Self.merged([withCookies, Self.format("2", ext: "m4a")]))?.contains("cookies") == true)

        var otherOption = Self.format("1", ext: "mp4")
        otherOption["downloader_options"] = ["ffmpeg_args": ["-x"]]
        #expect(reason(Self.merged([otherOption, Self.format("2", ext: "m4a")]))?.contains("ffmpeg_args") == true)
    }

    @Test func incompleteInfoStaysWithYtdlp() {
        var noFile = Self.merged()
        noFile["requested_downloads"] = nil
        #expect(reason(noFile) != nil)

        var noLink = Self.format("1", ext: "mp4")
        noLink["url"] = nil
        #expect(reason(Self.merged([noLink, Self.format("2", ext: "m4a")]))?.contains("no URL") == true)

        // Two formats of one id and extension would write the same file.
        #expect(reason(Self.merged([Self.format("1", ext: "mp4"), Self.format("1", ext: "mp4")]))?.contains("share") == true)
    }

    @Test func partNamesFollowYtdlp() {
        #expect(MediaRoute.partFileName(fullPath: "/w/Title.mp4", mergedExt: "mp4", formatId: "251", formatExt: "webm") == "/w/Title.f251.webm")
        // An extension that isn't the merge's stays part of the name.
        #expect(MediaRoute.partFileName(fullPath: "/w/Vol.2", mergedExt: "mkv", formatId: "1", formatExt: "mp4") == "/w/Vol.2.f1.mp4")
        #expect(MediaRoute.partFileName(fullPath: "/w/v1.0 demo.mkv", mergedExt: "mkv", formatId: "1", formatExt: "mp4") == "/w/v1.0 demo.f1.mp4")
    }

    @Test func splitextFollowsPython() {
        #expect(MediaRoute.splitext("/a/b.mp4") == ("/a/b", ".mp4"))
        #expect(MediaRoute.splitext("/a/.hidden") == ("/a/.hidden", ""))
        #expect(MediaRoute.splitext("/a/..x.mp4") == ("/a/..x", ".mp4"))
        #expect(MediaRoute.splitext("/a.b/c") == ("/a.b/c", ""))
        #expect(MediaRoute.splitext("/a/b.") == ("/a/b", "."))
        #expect(MediaRoute.splitext("/a/Phở 2.webm") == ("/a/Phở 2", ".webm"))
    }

    @Test func ratesReadLikeYtdlp() {
        #expect(MediaRoute.parseRate("50K") == 51_200)
        #expect(MediaRoute.parseRate("4.2M") == 4_404_019)
        #expect(MediaRoute.parseRate("1g") == 1_073_741_824)
        #expect(MediaRoute.parseRate("800") == 800)
        #expect(MediaRoute.parseRate(" 2M ") == 2_097_152)
        #expect(MediaRoute.parseRate(nil) == nil)
        #expect(MediaRoute.parseRate("") == nil)
        #expect(MediaRoute.parseRate("fast") == nil)
        #expect(MediaRoute.parseRate("0") == nil)
    }
}
