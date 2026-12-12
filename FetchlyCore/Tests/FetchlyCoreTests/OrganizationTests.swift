import Foundation
import GRDB
import Testing
@testable import FetchlyCore

struct CategoryRulesTests {
    private let rules = CategoryRules()

    @Test(arguments: [
        ("movie.MKV", FileCategory.video), ("song.flac", .audio), ("report.pdf", .document), ("src.tar.gz", .archive),
        ("Tool.dmg", .application), ("ubuntu.iso", .diskImage), ("notes", .other), ("picture.heic", .other),
    ])
    func byExtension(name: String, expected: FileCategory) {
        #expect(rules.classify(fileName: name, url: "https://example.com/download?id=1") == expected)
    }

    @Test func theLinkNamesTheFileWhenNoNameIsKnown() {
        #expect(rules.classify(fileName: nil, url: "https://example.com/files/setup.pkg?token=1") == .application)
    }

    @Test func mediaPagesAreVideoOrAudio() {
        #expect(rules.classify(fileName: nil, url: "https://www.youtube.com/watch?v=x", isMedia: true) == .video)
        #expect(rules.classify(fileName: nil, url: "https://www.youtube.com/watch?v=x", isMedia: true, audioOnly: true) == .audio)
    }

    @Test func theTypeDecidesWhenTheNameSaysNothing() {
        #expect(rules.classify(fileName: "download", url: "https://example.com/get", contentType: "video/mp4; codecs=avc1") == .video)
        #expect(rules.classify(fileName: "download", url: "https://example.com/get", contentType: "application/zip") == .archive)
        #expect(rules.classify(fileName: "download", url: "https://example.com/get", contentType: "image/png") == .other)
    }

    @Test func aHostTheUserNamedWinsOverEverything() {
        var custom = rules
        custom.settings[.document]?.hosts = ["docs.example.com"]
        #expect(custom.classify(fileName: "clip.mp4", url: "https://docs.example.com/clip.mp4") == .document)
        #expect(custom.classify(fileName: "clip.mp4", url: "https://eu.docs.example.com/clip.mp4") == .document)
        #expect(custom.classify(fileName: "clip.mp4", url: "https://notdocs.example.com/clip.mp4") == .video)
    }

    @Test func aRowUsesTheUsersChoiceThenItsFinishedFile() {
        var row = Download(url: "https://www.youtube.com/watch?v=x", title: "A song", formatSelector: "", outputDir: "/out", kind: .media)
        #expect(rules.category(of: row) == .video, "a media download still running")
        row.outputPath = "/out/A song.mp3"
        #expect(rules.category(of: row) == .audio, "finished, its file says audio")
        row.category = .document
        #expect(rules.category(of: row) == .document)
    }
}

struct OrganizationRepositoryTests {
    private func database() throws -> DatabaseQueue {
        try AppDatabase(inMemory: try DatabaseQueue()).dbQueue
    }

    @Test func aCategoryKeepsOnlyWhatWasChanged() throws {
        let db = try database()
        let repo = OrganizationRepository(dbQueue: db)
        #expect(try repo.categoryRules() == CategoryRules())

        var video = CategoryRules.defaults[.video]!
        video.folder = "/Movies"
        video.actions.reveal = true
        try repo.save(video, for: .video)
        #expect(try repo.categoryRules().settings(for: .video) == video)
        #expect(try repo.categoryRules().settings(for: .audio) == CategoryRules.defaults[.audio])

        try repo.save(CategoryRules.defaults[.video]!, for: .video)
        let stored = try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM categories") }
        #expect(stored == 0)
    }

    @Test func serverRulesAreSavedAndWhatTheAppLearnedStays() throws {
        let db = try database()
        let repo = OrganizationRepository(dbQueue: db)
        let downloads = DownloadRepository(dbQueue: db)
        try downloads.setHostCap(host: "cdn.example.com", cap: 3)
        #expect(try repo.hostRules().isEmpty, "a learned limit is not a rule")

        let rule = HostRule(host: "Example.com ", rateLimit: 1 << 20, headers: ["Referer": "https://example.com/"])
        try repo.save(rule)
        #expect(try repo.hostRules() == [HostRule(host: "example.com", rateLimit: 1 << 20, headers: ["Referer": "https://example.com/"])])

        try repo.save(HostRule(host: "cdn.example.com", rateLimit: 5 << 20))
        #expect(try downloads.hostCaps() == ["cdn.example.com": 3], "a rule without connections keeps the learned number")
        try repo.save(HostRule(host: "cdn.example.com", maxConnections: 6))
        #expect(try downloads.hostCaps().isEmpty, "the user's number replaces it")

        try repo.save(HostRule(host: "signin.example.com"))
        #expect(try repo.hostRules().contains { $0.host == "signin.example.com" }, "a rule with nothing set still shows")
        try repo.deleteHostRule(host: "signin.example.com")

        try downloads.setHostCap(host: "cdn.example.com", cap: 2)
        try repo.deleteHostRule(host: "cdn.example.com")
        try repo.deleteHostRule(host: "example.com")
        #expect(try repo.hostRules().isEmpty)
        #expect(try downloads.hostCaps() == ["cdn.example.com": 2])
    }

    @Test func theMostSpecificRuleApplies() {
        let rules = [HostRule(host: "example.com", maxConnections: 2), HostRule(host: "cdn.example.com", maxConnections: 6)]
        #expect(HostRule.matching("a.cdn.example.com", in: rules)?.maxConnections == 6)
        #expect(HostRule.matching("www.example.com", in: rules)?.maxConnections == 2)
        #expect(HostRule.matching("example.org", in: rules) == nil)
    }

    @Test func aRowCanBeMovedToACategoryAndBack() throws {
        let repo = DownloadRepository(dbQueue: try database())
        let id = try repo.insertQueued(
            request: StartDownloadRequest(url: "https://example.com/a.zip", title: "a.zip", formatSelector: "", outputDir: "/out", outputFormat: ""),
            kind: .http, engine: "http"
        )
        try repo.setCategory(id: id, .document)
        #expect(try repo.list().first?.category == .document)
        try repo.setCategory(id: id, nil)
        #expect(try repo.list().first?.category == nil)
    }

    /// Before, the numbers the app learned from 429s sat in `max_connections`.
    @Test func learnedNumbersMoveOutOfTheUsersColumn() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v2_engineState")
        try queue.write { try $0.execute(sql: "INSERT INTO host_rules (host, max_connections) VALUES ('slow.example.com', 2)") }
        let db = try AppDatabase(inMemory: queue)
        #expect(try DownloadRepository(dbQueue: db.dbQueue).hostCaps() == ["slow.example.com": 2])
        #expect(try OrganizationRepository(dbQueue: db.dbQueue).hostRules().isEmpty)
    }
}

struct HostRulePolicyTests {
    @Test func aRuleReplacesTheDefaultCeilingAndALearnedNumberStillHolds() {
        let policy = HostPolicy(defaultCap: 2, knownCaps: ["b.example.com": 3])
        policy.setRules([HostRule(host: "example.com", maxConnections: 5)])
        #expect(policy.cap(for: "a.example.com") == 5, "above the default ceiling")
        #expect(policy.cap(for: "b.example.com") == 3, "what the server allowed stays")
        #expect(policy.cap(for: "other.org") == 2)
    }

    @Test func aServerRuleLimitsEveryDownloadFromItTogether() {
        let limiter = RateLimiter()
        limiter.setHostRates([HostRule(host: "example.com", rateLimit: 1000)])
        #expect(limiter.rate(for: 1, host: "dl.example.com") == 1000)
        #expect(limiter.rate(for: 1, host: "example.org") == nil)
        _ = limiter.consume(250, for: 1, host: "dl.example.com", now: 100)
        let wait = limiter.consume(1000, for: 2, host: "example.com", now: 100)
        #expect(wait > 1.2 && wait < 1.3, "two downloads share the server's bucket: 1,250 bytes at 1,000 a second")
        #expect(limiter.consume(1000, for: 3, host: "example.org", now: 100) == 0)
    }
}

struct PostProcessorTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fetchly-post-\(UUID().uuidString)")

    private func makeZip() throws -> URL {
        let source = folder.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: source.appendingPathComponent("a.txt"))
        try Data("world".utf8).write(to: source.appendingPathComponent("inner/b.txt"))
        let zip = folder.appendingPathComponent("photos.v2.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
        process.arguments = ["-a", "-cf", zip.path, "-C", source.path, "a.txt", "inner"]
        try process.run()
        process.waitUntilExit()
        return zip
    }

    @Test func extractsIntoAFolderNamedAfterTheArchive() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let zip = try makeZip()
        #expect(PostProcessor.canExtract(zip.path))
        #expect(PostProcessor.canExtract("/x/backup.TAR.GZ"))
        #expect(!PostProcessor.canExtract("/x/notes.gz"), "a single compressed file is not an archive")

        let first = try await PostProcessor.extract(zip.path)
        #expect(first.lastPathComponent == "photos.v2")
        #expect(try String(contentsOf: first.appendingPathComponent("inner/b.txt"), encoding: .utf8) == "world")
        let second = try await PostProcessor.extract(zip.path)
        #expect(second.lastPathComponent == "photos.v2 (1)", "never into a folder that exists")
    }

    @Test func aBrokenArchiveFailsAndLeavesNoFolder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let broken = folder.appendingPathComponent("broken.zip")
        try Data("not a zip".utf8).write(to: broken)
        await #expect(throws: PostProcessor.Failure.self) { try await PostProcessor.extract(broken.path) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["broken.zip"])
    }

    /// The ffmpeg the app ships, built by scripts/build-ffmpeg.sh; a fresh
    /// clone has none until then.
    private static let bundledFFmpeg = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("vendor/binaries/ffmpeg")
    private static let hasFFmpeg = FileManager.default.isExecutableFile(atPath: bundledFFmpeg.path)

    private func makeClip(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let clip = folder.appendingPathComponent(name)
        let make = Process()
        make.executableURL = Self.bundledFFmpeg
        make.arguments = [
            "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=1",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1", "-c:v", "ffv1", "-c:a", "pcm_s16le", clip.path,
        ]
        try make.run()
        make.waitUntilExit()
        return clip
    }

    @Test(.enabled(if: hasFFmpeg))
    func convertsBesideTheOriginal() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = try makeClip("clip.mkv")

        let output = try await PostProcessor.convert(clip.path, to: .m4a, ffmpeg: Self.bundledFFmpeg)
        #expect(output.lastPathComponent == "clip.m4a")
        #expect(FileManager.default.fileExists(atPath: clip.path), "the original stays")
        #expect((try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int ?? 0) > 1000)
    }

    /// Every preset works with the ffmpeg the app ships, which has no GPL
    /// encoders: H.264 comes from VideoToolbox, MP3 from LAME.
    @Test(.enabled(if: hasFFmpeg), arguments: [ConvertPreset.mp4, .mp3, .m4a])
    func everyPresetWorksWithTheBundledFFmpeg(_ preset: ConvertPreset) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = try makeClip("clip.mkv")

        let output = try await PostProcessor.convert(clip.path, to: preset, ffmpeg: Self.bundledFFmpeg)
        #expect(output.pathExtension == preset.rawValue)
        #expect((try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int ?? 0) > 1000)
    }
}
