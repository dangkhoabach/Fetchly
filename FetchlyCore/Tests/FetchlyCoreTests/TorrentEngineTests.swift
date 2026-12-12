import CryptoKit
import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// The torrent engine against a second libtorrent session that seeds made-up
/// files. Both sessions use only the loopback interface, without trackers,
/// DHT, local discovery or port mapping, so nothing leaves the Mac.
@Suite(.serialized)
struct TorrentEngineTests {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-torrent-\(UUID().uuidString)", isDirectory: true)
    private var source: URL { root.appendingPathComponent("source", isDirectory: true) }
    private var outputDir: URL { root.appendingPathComponent("out", isDirectory: true) }

    static func loopback(ratio: Double? = nil, minutes: Int? = nil) -> TorrentSettings {
        TorrentSettings(
            userAgent: "Fetchly/test", peerFingerprint: "-FE0000-", interfaceName: "lo0",
            dht: false, localDiscovery: false, portMapping: false, ratioLimit: ratio, seedingMinutes: minutes
        )
    }

    static let timing = TorrentEngine.Timing(
        tick: .milliseconds(50), resumeTimeout: .seconds(5), progressSave: .milliseconds(200),
        resumeSave: .seconds(120), idleClose: .milliseconds(300)
    )

    struct Swarm {
        let seeder: TorrentSession
        let port: Int
        let metadata: Data
        let info: TorrentInfo
        /// Each file's bytes by its path inside the torrent.
        let content: [String: Data]
    }

    /// Seeds `files` (paths inside a folder named `name`), or one file named
    /// `name` when `files` is nil. `upload` slows the seeder down: a limit on
    /// the torrent itself, since libtorrent doesn't limit the session's
    /// speed for peers on the local network.
    private func swarm(name: String, files: [String: Int]? = nil, single: Int = 0, upload: Int64? = nil) async throws -> Swarm {
        var content: [String: Data] = [:]
        let top = source.appendingPathComponent(name)
        if let files {
            for (path, size) in files {
                let url = top.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = Self.bytes(size)
                try data.write(to: url)
                content[name + "/" + path] = data
            }
        } else {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let data = Self.bytes(single)
            try data.write(to: top)
            content[name] = data
        }
        let metadata = try TorrentInfo.create(path: top.path)
        let seeder = try #require(TorrentSession(settings: Self.loopback()))
        try seeder.add(id: 1, savePath: source.path, torrent: metadata, magnet: nil, resume: nil, priorities: nil)
        seeder.setLimits(id: 1, download: nil, upload: upload)
        try await until("the seeder checked its files") { seeder.status(id: 1)?.state == .seeding && seeder.listenPort > 0 }
        return Swarm(seeder: seeder, port: seeder.listenPort, metadata: metadata, info: try TorrentInfo.parse(metadata), content: content)
    }

    private static func bytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    private struct Harness {
        let repo: DownloadRepository
        let engine: TorrentEngine
        let log: EventLog
        let job: DownloadJob
        var id: Int64 { job.id }
    }

    private func harness(
        _ swarm: Swarm, storeMetadata: Bool, priorities: [UInt8]? = nil, settings: TorrentSettings = loopback()
    ) throws -> Harness {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let magnet = try #require(TorrentInfo.magnetLink(for: swarm.metadata))
        let request = StartDownloadRequest(
            url: magnet, title: magnet, formatSelector: "", outputDir: outputDir.path, outputFormat: "",
            filePriorities: priorities
        )
        let id = try repo.insertQueued(request: request, kind: .torrent, engine: "libtorrent")
        if storeMetadata {
            try repo.saveTorrentMetadata(id: id, swarm.metadata, infoHash: swarm.info.infoHash, name: swarm.info.name)
        }
        let engine = TorrentEngine(store: repo, settings: settings, timing: Self.timing)
        let log = EventLog(engine.events)
        return Harness(repo: repo, engine: engine, log: log, job: DownloadJob(id: id, request: request, workDir: root))
    }

    /// The first event that `matches`, connecting the engine to the seeder
    /// while it waits.
    private func event(
        _ harness: Harness, _ swarm: Swarm, timeout: Duration = .seconds(30), _ matches: @Sendable (EngineEvent) -> Bool
    ) async -> EngineEvent? {
        let deadline = ContinuousClock.now + timeout
        var lastConnect = ContinuousClock.now - .seconds(1)
        while ContinuousClock.now < deadline {
            if let found = await harness.log.first(where: matches) { return found }
            if ContinuousClock.now - lastConnect > .milliseconds(500) {
                await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
                lastConnect = .now
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("no matching event; saw \(await harness.log.events)")
        return nil
    }

    private static func ended(_ event: EngineEvent) -> Bool {
        switch event {
        case .completed, .failed, .paused, .canceled: return true
        case .progress, .finishing: return false
        }
    }

    private func until(_ what: String, timeout: Duration = .seconds(15), _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func expectSameFiles(_ swarm: Swarm, skipping skipped: Set<String> = []) throws {
        for (path, data) in swarm.content {
            let url = outputDir.appendingPathComponent(path)
            if skipped.contains(path) {
                #expect(!FileManager.default.fileExists(atPath: url.path), "\(path) was skipped")
            } else {
                #expect(sha(try Data(contentsOf: url)) == sha(data), "\(path) differs")
            }
        }
    }

    // MARK: - Downloads

    /// A .torrent file of a folder: every file arrives as the seeder has it,
    /// marked as downloaded, and the torrent goes on seeding until stopped.
    @Test func aTorrentFileDownloadsEveryFileAndSeeds() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "set", files: ["a.bin": 3 << 20, "sub/b.bin": 1 << 20])
        let harness = try harness(swarm, storeMetadata: true)

        try await harness.engine.start(harness.job)
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("set").path))
        #expect(await harness.log.events.contains(.finishing(id: harness.id)))
        try expectSameFiles(swarm)
        let file = outputDir.appendingPathComponent("set/a.bin").path
        #expect(getxattr(file, "com.apple.quarantine", nil, 0, 0, 0) > 0)

        let state = try #require(try harness.repo.torrentState(id: harness.id))
        #expect(state.resumeData != nil)
        #expect(state.seeding)
        #expect(await harness.engine.isSeeding(id: harness.id))
        #expect(await harness.engine.snapshot(id: harness.id) == nil, "a seeding torrent is no job of the queue")

        await harness.engine.stopSeeding(id: harness.id)
        try await until("seeding stopped") { await !harness.engine.isSeeding(id: harness.id) }
        try await until("the session closed") { await !harness.engine.hasSession }
        #expect(try harness.repo.torrentState(id: harness.id)?.seeding == false)
        try expectSameFiles(swarm)
    }

    /// A magnet link gets the metadata from its peer, keeps it, and names
    /// the row after the torrent. A ratio of 0 doesn't seed at all.
    @Test func aMagnetLinkFetchesItsMetadataFromThePeer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "disc.iso", single: 2 << 20)
        let harness = try harness(swarm, storeMetadata: false, settings: Self.loopback(ratio: 0))

        try await harness.engine.start(harness.job)
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("disc.iso").path))
        try expectSameFiles(swarm)

        let state = try #require(try harness.repo.torrentState(id: harness.id))
        #expect(state.metadata.map { try? TorrentInfo.parse($0).infoHash } == swarm.info.infoHash)
        #expect(state.infoHash == swarm.info.infoHash)
        #expect(!state.seeding)
        #expect(try harness.repo.list().first?.title == "disc.iso")
        #expect(await !harness.engine.isSeeding(id: harness.id))
        try await until("the session closed") { await !harness.engine.hasSession }
    }

    /// Paused halfway, the torrent leaves resume data and continues from it
    /// to the same bytes.
    @Test func aPausedTorrentContinuesFromItsResumeData() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "slow.bin", single: 4 << 20, upload: 1 << 20)
        let harness = try harness(swarm, storeMetadata: true, settings: Self.loopback(ratio: 0))

        try await harness.engine.start(harness.job)
        try await until("a part arrived") {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            return (await harness.engine.snapshot(id: harness.id)?.downloadedBytes ?? 0) > 1 << 20
        }
        await harness.engine.pause(id: harness.id)
        let paused = await event(harness, swarm, Self.ended)
        #expect(paused == .paused(id: harness.id))
        #expect(try harness.repo.torrentState(id: harness.id)?.resumeData != nil)
        #expect(await harness.engine.snapshot(id: harness.id) == nil)
        let written = try #require(try harness.repo.progress(id: harness.id)?.written)
        #expect(written > 0 && written < 4 << 20)

        await harness.log.clear()
        try await harness.engine.start(harness.job)
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("slow.bin").path))
        try expectSameFiles(swarm)
    }

    /// A file set to 0 is never written.
    @Test func aSkippedFileIsNotDownloaded() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "pick", files: ["keep.bin": 1 << 20, "skip.bin": 1 << 20])
        let priorities = swarm.info.files.map { $0.path.hasSuffix("skip.bin") ? UInt8(0) : 4 }
        let harness = try harness(swarm, storeMetadata: true, priorities: priorities, settings: Self.loopback(ratio: 0))

        try await harness.engine.start(harness.job)
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("pick").path))
        try expectSameFiles(swarm, skipping: ["pick/skip.bin"])
    }

    /// Cancelled with its data, nothing it wrote stays.
    @Test func cancelDeletesWhatWasDownloaded() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "gone.bin", single: 4 << 20, upload: 512 << 10)
        let harness = try harness(swarm, storeMetadata: true)

        try await harness.engine.start(harness.job)
        try await until("a part arrived") {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            return (await harness.engine.snapshot(id: harness.id)?.downloadedBytes ?? 0) > 256 << 10
        }
        await harness.engine.cancel(id: harness.id, deleteData: true)
        #expect(await event(harness, swarm, Self.ended) == .canceled(id: harness.id))
        let file = outputDir.appendingPathComponent("gone.bin").path
        try await until("the file was deleted") { !FileManager.default.fileExists(atPath: file) }
        #expect(try harness.repo.torrentState(id: harness.id)?.resumeData == nil)
    }

    // MARK: - Metadata

    /// A magnet link's metadata comes from its peer, and nothing else is
    /// written anywhere.
    @Test func aMagnetLinksMetadataArrivesFromItsPeer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "probe-\(UUID().uuidString).bin", single: 1 << 20)
        let harness = try harness(swarm, storeMetadata: false)
        let magnet = try #require(TorrentInfo.magnetLink(for: swarm.metadata)) + "&x.pe=127.0.0.1:\(swarm.port)"

        let metadata = try await harness.engine.fetchMetadata(magnet: magnet, timeout: .seconds(20))
        #expect(try TorrentInfo.parse(metadata).infoHash == swarm.info.infoHash)
        let stray = FileManager.default.temporaryDirectory.appendingPathComponent(swarm.info.name).path
        #expect(!FileManager.default.fileExists(atPath: stray))
        try await until("the session closed") { await !harness.engine.hasSession }

        // Right after, the same torrent downloads as a row.
        try await harness.engine.start(harness.job)
        #expect(await event(harness, swarm, Self.ended) == .completed(
            id: harness.id, outputPath: outputDir.appendingPathComponent(swarm.info.name).path
        ))
    }

    @Test func aMagnetWithoutPeersTimesOutOrIsCancelled() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "lonely.bin", single: 64 << 10)
        let harness = try harness(swarm, storeMetadata: false)
        let magnet = try #require(TorrentInfo.magnetLink(for: swarm.metadata))

        await #expect(throws: TorrentError.metadataTimedOut) {
            try await harness.engine.fetchMetadata(magnet: magnet, timeout: .milliseconds(500))
        }
        let waiting = Task { try await harness.engine.fetchMetadata(magnet: magnet, timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(200))
        let started = ContinuousClock.now
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    /// A .torrent file from disk and from a web server, read the same.
    @Test func aTorrentFileIsReadFromDiskOrTheWeb() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("web.bin")
        try Self.bytes(100_000).write(to: file)
        let metadata = try TorrentInfo.create(path: file.path)
        let saved = source.appendingPathComponent("web.torrent")
        try metadata.write(to: saved)

        let fromDisk = try await TorrentOffer.read(from: saved, userAgent: "Fetchly/test")
        #expect(fromDisk.metadata == metadata)
        var behavior = TestHTTPServer.Behavior()
        behavior.contentType = "application/x-bittorrent"
        let server = try TestHTTPServer(body: metadata, behavior: behavior)
        defer { server.stop() }
        let fromWeb = try await TorrentOffer.read(from: server.url, userAgent: "Fetchly/test")
        #expect(fromWeb == fromDisk)
        #expect(fromWeb.magnet == TorrentInfo.magnetLink(for: metadata))

        let junk = try TestHTTPServer(body: Data("<html></html>".utf8))
        defer { junk.stop() }
        await #expect(throws: TorrentError.self) { try await TorrentOffer.read(from: junk.url, userAgent: "Fetchly/test") }
    }

    // MARK: - Through the manager

    /// Queued through the app's entry point, finished, seeding, then seeding
    /// again after the app opens again, until stopped and discarded.
    @Test func aTorrentSeedsAgainAfterTheAppOpensAgain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "relaunch", files: ["one.bin": 1 << 20, "two.bin": 512 << 10])
        let queue = try AppDatabase(inMemory: DatabaseQueue()).dbQueue
        let repo = DownloadRepository(dbQueue: queue)
        func manager() -> DownloadManager {
            DownloadManager(
                ytdlpURL: URL(fileURLWithPath: "/usr/bin/false"), ffmpegURL: nil, downloadRepo: repo,
                partialsDirectory: root.appendingPathComponent("partials"), torrentSettings: Self.loopback()
            )
        }
        // The seeder's address in the link stands in for trackers and DHT.
        let magnet = try #require(TorrentInfo.magnetLink(for: swarm.metadata)) + "&x.pe=127.0.0.1:\(swarm.port)"
        let request = StartDownloadRequest(
            url: magnet, title: "", formatSelector: "", outputDir: outputDir.path, outputFormat: ""
        )

        let first = manager()
        let id = try await first.start(request, kind: .torrent, torrentMetadata: swarm.metadata)
        try await until("completed", timeout: .seconds(30)) { try repo.status(id: id) == .completed }
        let row = try #require(try repo.list().first)
        #expect(row.kind == .torrent)
        #expect(row.title == "relaunch")
        #expect(row.outputPath == outputDir.appendingPathComponent("relaunch").path)
        try expectSameFiles(swarm)
        #expect(try repo.duplicate(ofTorrent: swarm.info.infoHash) == .downloaded(
            id: id, title: "relaunch", path: outputDir.appendingPathComponent("relaunch").path
        ))
        #expect(await first.torrentStatus(downloadId: id) != nil)
        await first.shutdown()
        #expect(try repo.torrentState(id: id)?.seeding == true)

        let second = manager()
        await second.restore()
        try await until("seeding again") { await second.torrentStatus(downloadId: id)?.state == .seeding }
        await second.stopSeeding(downloadId: id)
        try await until("seeding stopped") { await second.torrentStatus(downloadId: id) == nil }
        await second.discardData(downloadId: id)
        #expect(try repo.torrentState(id: id) == nil)
        try expectSameFiles(swarm)
    }

    // MARK: - Pieces

    @Test func removeFilesDeletesOnlyWhatTheTorrentWrote() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let top = source.appendingPathComponent("set")
        try FileManager.default.createDirectory(at: top.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data(count: 1000).write(to: top.appendingPathComponent("a.bin"))
        try Data(count: 1000).write(to: top.appendingPathComponent("sub/b.bin"))
        let metadata = try TorrentInfo.create(path: top.path)
        let info = try TorrentInfo.parse(metadata)

        // The same files where it downloaded, a note the user added to its
        // folder, a file beside it, and libtorrent's part file.
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: top, to: outputDir.appendingPathComponent("set"))
        try Data("mine".utf8).write(to: outputDir.appendingPathComponent("set/note.txt"))
        try Data("other".utf8).write(to: outputDir.appendingPathComponent("other.txt"))
        try Data(count: 10).write(to: outputDir.appendingPathComponent("." + info.infoHash + ".parts"))

        TorrentEngine.removeFiles(of: metadata, in: outputDir.path)
        let left = try FileManager.default.subpathsOfDirectory(atPath: outputDir.path).sorted()
        #expect(left == ["other.txt", "set", "set/note.txt"])
    }

    @Test func seedingStopsAtEitherLimit() {
        let status = TorrentStatus(
            state: .seeding, paused: false, hasMetadata: true, progress: 1, wanted: 1000, done: 1000,
            allTimeUpload: 500, allTimeDownload: 1000, downloadRate: 0, uploadRate: 0, peers: 0, seeds: 0,
            piecesTotal: 1, piecesDone: 1, seedingSeconds: 600, name: "x", error: nil
        )
        #expect(!TorrentEngine.limitReached(ratio: 1, minutes: 60, status: status))
        #expect(TorrentEngine.limitReached(ratio: 0.5, minutes: 60, status: status))
        #expect(TorrentEngine.limitReached(ratio: 1, minutes: 10, status: status))
        #expect(!TorrentEngine.limitReached(ratio: nil, minutes: nil, status: status))
    }

    @Test func thePeerIdNamesFetchlyAndItsVersion() {
        #expect(TorrentSettings.fingerprint(version: "3.3.0") == "-FE3300-")
        #expect(TorrentSettings.fingerprint(version: "12.1") == "-FE9100-")
    }

    @Test func aTorrentFileIsReadWithoutASession() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("notes.txt")
        try Data(count: 70000).write(to: file)
        let metadata = try TorrentInfo.create(path: file.path)
        let info = try TorrentInfo.parse(metadata)
        #expect(info.name == "notes.txt")
        #expect(info.totalSize == 70000)
        #expect(info.infoHash.count == 40)
        #expect(!info.isPrivate)
        #expect(info.files.filter { !$0.isPad }.map(\.path) == ["notes.txt"])
        let magnet = try #require(TorrentInfo.magnetLink(for: metadata))
        #expect(magnet.hasPrefix("magnet:?") && magnet.contains(info.infoHash))
        #expect(TorrentInfo.infoHash(ofMagnet: magnet) == info.infoHash)
        #expect(TorrentInfo.infoHash(ofMagnet: "magnet:?dn=nothing") == nil)
        // The shim's own words come through, not an empty message.
        #expect {
            try TorrentInfo.parse(Data("not a torrent".utf8))
        } throws: { error in
            guard case TorrentError.rejected(let message) = error else { return false }
            return message.count > 3
        }
        let offer = try TorrentOffer(metadata: metadata)
        #expect(offer.magnet == magnet && offer.info == info)
    }
}

/// Every event an engine reports, kept for the test to look through.
actor EventLog {
    private(set) var events: [EngineEvent] = []

    init(_ stream: AsyncStream<EngineEvent>) {
        Task { [weak self] in
            for await event in stream {
                await self?.add(event)
            }
        }
    }

    private func add(_ event: EngineEvent) {
        events.append(event)
    }

    func first(where matches: (EngineEvent) -> Bool) -> EngineEvent? {
        events.first(where: matches)
    }

    func clear() {
        events.removeAll()
    }
}
