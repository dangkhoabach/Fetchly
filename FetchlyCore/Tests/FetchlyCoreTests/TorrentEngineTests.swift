import CryptoKit
import Foundation
import GRDB
import os
import Testing
@testable import FetchlyCore
@testable import FetchlyTorrent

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
        _ swarm: Swarm, storeMetadata: Bool, priorities: [UInt8]? = nil, sequential: Bool? = nil,
        settings: TorrentSettings = loopback(), magnetSuffix: String = "",
        backend: any TorrentBackend = LibtorrentBackend()
    ) throws -> Harness {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let magnet = try #require(TorrentInfo.magnetLink(for: swarm.metadata)) + magnetSuffix
        let request = StartDownloadRequest(
            url: magnet, title: magnet, formatSelector: "", outputDir: outputDir.path, outputFormat: "",
            filePriorities: priorities, sequential: sequential
        )
        let id = try repo.insertQueued(request: request, kind: .torrent, engine: "libtorrent")
        if storeMetadata {
            try repo.saveTorrentMetadata(id: id, swarm.metadata, infoHash: swarm.info.infoHash, name: swarm.info.name)
        }
        let engine = TorrentEngine(store: repo, settings: settings, backend: backend, timing: Self.timing)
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

    private func expectSameFiles(_ swarm: Swarm, skipping skipped: Set<String> = [], in folder: URL? = nil) throws {
        for (path, data) in swarm.content {
            let url = (folder ?? outputDir).appendingPathComponent(path)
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

    // MARK: - Changes while it runs

    /// A file skipped at first and wanted halfway arrives too.
    @Test func aFileChoiceChangesWhileItDownloads() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "late", files: ["first.bin": 2 << 20, "second.bin": 1 << 20], upload: 1 << 20)
        let skipSecond = swarm.info.files.map { $0.path.hasSuffix("second.bin") ? UInt8(0) : 4 }
        let harness = try harness(swarm, storeMetadata: true, priorities: skipSecond, settings: Self.loopback(ratio: 0))

        try await harness.engine.start(harness.job)
        try await until("a part arrived") {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            return (await harness.engine.snapshot(id: harness.id)?.downloadedBytes ?? 0) > 256 << 10
        }
        #expect(await harness.engine.snapshot(id: harness.id)?.totalBytes == 2 << 20)
        await harness.engine.setFilePriorities(id: harness.id, swarm.info.files.map { _ in 4 })
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("late").path))
        try expectSameFiles(swarm)
    }

    /// In order, both ends of the file come first: it can open in a player
    /// long before it is complete.
    @Test func inOrderABigFileCanPlayBeforeItIsDone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "film.mp4", single: 4 << 20, upload: 256 << 10)
        let harness = try harness(swarm, storeMetadata: true, sequential: true)

        try await harness.engine.start(harness.job)
        var seen: TorrentDetails?
        try await until("the file could play", timeout: .seconds(20)) {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            seen = await harness.engine.details(id: harness.id)
            guard let seen, let file = seen.files.first else { return false }
            return TorrentEngine.canPreview(file, pieces: seen.pieces)
        }
        let details = try #require(seen)
        let file = try #require(details.files.first)
        #expect(file.done < file.size, "it could play before it was done")
        #expect(details.pieces.last == true, "the last piece came early")
        #expect(details.pieces.filter { $0 }.count < details.pieces.count / 2)
        await harness.engine.cancel(id: harness.id, deleteData: true)
    }

    /// Per torrent, a download limit holds it back until lifted, and a
    /// ratio of 0 ends seeding.
    @Test func aTorrentsOwnLimitsApply() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "capped.bin", single: 4 << 20)
        let harness = try harness(swarm, storeMetadata: true, settings: Self.loopback(ratio: -1, minutes: -1))
        try await harness.engine.setLimits(id: harness.id, TorrentLimits(downloadLimit: 256 << 10))
        #expect(try harness.repo.torrentState(id: harness.id)?.limits == TorrentLimits(downloadLimit: 256 << 10))

        try await harness.engine.start(harness.job)
        for _ in 0..<40 {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            try await Task.sleep(for: .milliseconds(50))
        }
        let early = await harness.engine.snapshot(id: harness.id)?.downloadedBytes ?? 0
        #expect(early < 2 << 20, "held to its limit, not at loopback speed: \(early)")

        try await harness.engine.setLimits(id: harness.id, TorrentLimits())
        #expect(await event(harness, swarm, Self.ended) == .completed(
            id: harness.id, outputPath: outputDir.appendingPathComponent("capped.bin").path
        ))
        #expect(await harness.engine.isSeeding(id: harness.id), "a negative limit never ends seeding")
        try await harness.engine.setLimits(id: harness.id, TorrentLimits(ratioLimit: 0))
        try await until("seeding stopped") { await !harness.engine.isSeeding(id: harness.id) }
    }

    /// Trackers edited while it runs stay so after a pause, even ones the
    /// magnet link named.
    @Test func editedTrackersOutliveAPause() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "tracked.bin", single: 4 << 20, upload: 512 << 10)
        let harness = try harness(
            swarm, storeMetadata: true, settings: Self.loopback(ratio: 0),
            magnetSuffix: "&tr=http%3A%2F%2F127.0.0.1%3A9%2Fannounce"
        )

        try await harness.engine.start(harness.job)
        #expect(await harness.engine.details(id: harness.id)?.trackers.map(\.url) == ["http://127.0.0.1:9/announce"])
        await harness.engine.setTrackers(id: harness.id, [("http://127.0.0.1:7/announce", 0), ("udp://127.0.0.1:8", 1)])
        try await until("the trackers changed") {
            await harness.engine.details(id: harness.id)?.trackers.map(\.url) == ["http://127.0.0.1:7/announce", "udp://127.0.0.1:8"]
        }
        await harness.engine.pause(id: harness.id)
        #expect(await event(harness, swarm, Self.ended) == .paused(id: harness.id))

        await harness.log.clear()
        try await harness.engine.start(harness.job)
        let trackers = await harness.engine.details(id: harness.id)?.trackers
        #expect(trackers?.map(\.url) == ["http://127.0.0.1:7/announce", "udp://127.0.0.1:8"])
        #expect(trackers?.map(\.tier) == [0, 1])
        await harness.engine.cancel(id: harness.id, deleteData: true)
    }

    /// A file changed on disk after it finished: a recheck finds it, and
    /// seeding stops rather than download it again.
    @Test func aRecheckFindsAChangedFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "checked.bin", single: 1 << 20)
        let harness = try harness(swarm, storeMetadata: true)
        try await harness.engine.start(harness.job)
        _ = await event(harness, swarm, Self.ended)
        #expect(await harness.engine.isSeeding(id: harness.id))

        let file = outputDir.appendingPathComponent("checked.bin")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(repeating: 0, count: 4096))
        try handle.close()
        await harness.engine.recheck(id: harness.id)
        try await until("seeding stopped") { await !harness.engine.isSeeding(id: harness.id) }
        #expect(try harness.repo.torrentState(id: harness.id)?.seeding == false)

        // Out of the session, a recheck waits for the next start.
        try await until("out of the session") { await harness.engine.status(id: harness.id) == nil }
        #expect(try harness.repo.torrentState(id: harness.id)?.resumeData != nil)
        await harness.engine.recheck(id: harness.id)
        #expect(try harness.repo.torrentState(id: harness.id)?.resumeData == nil)
    }

    /// While seeding, the files move through libtorrent and the row
    /// follows; a file of the same name in the way stops the move.
    @Test func aSeedingTorrentMovesToAnotherFolder() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "box", files: ["a.bin": 1 << 20, "in/b.bin": 256 << 10])
        let harness = try harness(swarm, storeMetadata: true, settings: Self.loopback(ratio: -1))
        try await harness.engine.start(harness.job)
        let end = await event(harness, swarm, Self.ended)
        guard case .completed(_, let outputPath) = end else { return }
        try harness.repo.setStatus(id: harness.id, status: .completed)
        try harness.repo.setOutputPath(id: harness.id, outputPath: outputPath)

        let target = root.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: target.appendingPathComponent("box"), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: target.appendingPathComponent("box/a.bin"))
        await #expect(throws: TorrentError.self) { try await harness.engine.move(id: harness.id, to: target.path) }
        #expect(try harness.repo.request(id: harness.id)?.outputDir == outputDir.path)
        try expectSameFiles(swarm)
        try FileManager.default.removeItem(at: target)

        try await harness.engine.move(id: harness.id, to: target.path)
        #expect(await harness.engine.isSeeding(id: harness.id))
        #expect(try harness.repo.request(id: harness.id)?.outputDir == target.path)
        #expect(try harness.repo.outputPath(id: harness.id) == target.appendingPathComponent("box").path)
        #expect(!FileManager.default.fileExists(atPath: outputDir.appendingPathComponent("box").path))
        for (path, data) in swarm.content {
            #expect(try Data(contentsOf: target.appendingPathComponent(path)) == data)
        }
        await harness.engine.stopSeeding(id: harness.id)
        try await until("seeding stopped") { await !harness.engine.isSeeding(id: harness.id) }
    }

    /// Out of the session, the files move directly, part file included;
    /// one in the way moves nothing, and nothing is left behind.
    @Test func stoppedTorrentFilesMoveDirectly() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let top = source.appendingPathComponent("set")
        try FileManager.default.createDirectory(at: top.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data(count: 1000).write(to: top.appendingPathComponent("a.bin"))
        try Data(count: 1000).write(to: top.appendingPathComponent("sub/b.bin"))
        let metadata = try TorrentInfo.create(path: top.path)
        let info = try TorrentInfo.parse(metadata)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: top, to: outputDir.appendingPathComponent("set"))
        // An unfinished file under its partial name.
        try FileManager.default.moveItem(
            at: outputDir.appendingPathComponent("set/sub/b.bin"),
            to: outputDir.appendingPathComponent("set/sub/b.bin.fetchlydownload")
        )
        try Data(count: 10).write(to: outputDir.appendingPathComponent("." + info.infoHash + ".parts"))
        let target = root.appendingPathComponent("elsewhere")

        try FileManager.default.createDirectory(at: target.appendingPathComponent("set"), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: target.appendingPathComponent("set/a.bin"))
        #expect(throws: TorrentError.self) {
            try TorrentEngine.moveFiles(of: info, from: self.outputDir.path, to: target.path)
        }
        #expect(FileManager.default.fileExists(atPath: outputDir.appendingPathComponent("set/a.bin").path))
        try FileManager.default.removeItem(at: target)

        try TorrentEngine.moveFiles(of: info, from: outputDir.path, to: target.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outputDir.path).isEmpty)
        let moved = try FileManager.default.subpathsOfDirectory(atPath: target.path).sorted()
        #expect(moved == ["." + info.infoHash + ".parts", "set", "set/a.bin", "set/sub", "set/sub/b.bin.fetchlydownload"])
    }

    /// The row's folder and finished path follow a move; a path outside the
    /// old folder stays.
    @Test func aRowFollowsItsFilesToANewFolder() throws {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let request = StartDownloadRequest(url: "magnet:?xt=urn:btih:0", title: "", formatSelector: "", outputDir: "/a/b", outputFormat: "")
        let id = try repo.insertQueued(request: request, kind: .torrent, engine: "libtorrent")
        try repo.setOutputPath(id: id, outputPath: "/a/b/set")
        try repo.relocate(id: id, outputDir: "/c")
        #expect(try repo.request(id: id)?.outputDir == "/c")
        #expect(try repo.outputPath(id: id) == "/c/set")
        #expect(try repo.list().first?.outputDir == "/c")

        try repo.setOutputPath(id: id, outputPath: "/other/set")
        try repo.relocate(id: id, outputDir: "/d")
        #expect(try repo.outputPath(id: id) == "/other/set")
        try repo.updateRequest(id: id) { $0.sequential = true }
        #expect(try repo.request(id: id)?.sequential == true)
    }

    @Test func aFileCanPlayOnceItsEndsAreIn() {
        func file(_ first: Int, _ last: Int, done: Int64 = 0, priority: UInt8 = 4) -> TorrentFile {
            TorrentFile(path: "f", size: 100, done: done, priority: priority, isPad: false, firstPiece: first, lastPiece: last)
        }
        let pieces = [true, true, false, false, false, false, false, false, false, false, false, true]
        // Pieces 0 to 11: the first 2 (a tenth, rounded up) and the last.
        #expect(TorrentEngine.canPreview(file(0, 11), pieces: pieces))
        #expect(!TorrentEngine.canPreview(file(1, 11), pieces: pieces), "its second piece is missing")
        #expect(!TorrentEngine.canPreview(file(0, 10), pieces: pieces), "its last piece is missing")
        #expect(!TorrentEngine.canPreview(file(2, 11), pieces: pieces), "its first piece is missing")
        #expect(!TorrentEngine.canPreview(file(0, 11, priority: 0), pieces: pieces), "skipped")
        #expect(TorrentEngine.canPreview(file(5, 6, done: 100), pieces: pieces), "complete")
        #expect(!TorrentEngine.canPreview(file(1, 20), pieces: pieces))
    }

    // MARK: - Sources and networks

    /// With no peer at all, a web server that has the file serves it.
    @Test func aWebSeedServesTheFileWithoutPeers() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let data = Self.bytes(1 << 20)
        let file = source.appendingPathComponent("mirror.bin")
        try data.write(to: file)
        let server = try TestHTTPServer(body: data)
        defer { server.stop() }
        let metadata = try TorrentInfo.create(path: file.path, webSeed: server.url.absoluteString)

        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let magnet = try #require(TorrentInfo.magnetLink(for: metadata))
        let request = StartDownloadRequest(url: magnet, title: "", formatSelector: "", outputDir: outputDir.path, outputFormat: "")
        let id = try repo.insertQueued(request: request, kind: .torrent, engine: "libtorrent")
        let info = try TorrentInfo.parse(metadata)
        try repo.saveTorrentMetadata(id: id, metadata, infoHash: info.infoHash, name: info.name)
        let engine = TorrentEngine(store: repo, settings: Self.loopback(ratio: 0), backend: LibtorrentBackend(), timing: Self.timing)
        let log = EventLog(engine.events)

        try await engine.start(DownloadJob(id: id, request: request, workDir: root))
        try await until("completed", timeout: .seconds(30)) { await log.first(where: Self.ended) != nil }
        #expect(await log.first(where: Self.ended) == .completed(id: id, outputPath: outputDir.appendingPathComponent("mirror.bin").path))
        #expect(try Data(contentsOf: outputDir.appendingPathComponent("mirror.bin")) == data)
        #expect(server.requests.contains { $0.path.hasSuffix("/file") })
    }

    /// Bound to a network interface that isn't there, nothing connects: no
    /// traffic falls back to another network.
    @Test func boundToAMissingInterfaceNothingConnects() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "nowhere.bin", single: 256 << 10)
        var settings = Self.loopback()
        settings.interfaceName = "fetchly9"
        let harness = try harness(swarm, storeMetadata: false, settings: settings, magnetSuffix: "&x.pe=127.0.0.1:\(swarm.port)")

        try await harness.engine.start(harness.job)
        for _ in 0..<30 {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            try await Task.sleep(for: .milliseconds(100))
        }
        let status = try #require(await harness.engine.status(id: harness.id))
        #expect(status.peers == 0)
        #expect(!status.hasMetadata)
        #expect(await harness.log.first(where: Self.ended) == nil)
        await harness.engine.cancel(id: harness.id, deleteData: true)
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

        let fromDisk = try await TorrentOffer.read(from: saved, userAgent: "Fetchly/test", backend: LibtorrentBackend())
        #expect(fromDisk.metadata == metadata)
        var behavior = TestHTTPServer.Behavior()
        behavior.contentType = "application/x-bittorrent"
        let server = try TestHTTPServer(body: metadata, behavior: behavior)
        defer { server.stop() }
        let fromWeb = try await TorrentOffer.read(from: server.url, userAgent: "Fetchly/test", backend: LibtorrentBackend())
        #expect(fromWeb == fromDisk)
        #expect(fromWeb.magnet == TorrentInfo.magnetLink(for: metadata))

        let junk = try TestHTTPServer(body: Data("<html></html>".utf8))
        defer { junk.stop() }
        await #expect(throws: TorrentError.self) { try await TorrentOffer.read(from: junk.url, userAgent: "Fetchly/test", backend: LibtorrentBackend()) }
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
                partialsDirectory: root.appendingPathComponent("partials"), torrentSettings: Self.loopback(),
                torrentBackend: LibtorrentBackend()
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
        #expect(await second.torrentDetails(downloadId: id)?.status?.state == .seeding)
        let pieces = await second.torrentPieces(downloadId: id)
        #expect(!pieces.isEmpty && pieces.allSatisfy { $0 }, "a seeding torrent has every piece")
        await second.stopSeeding(downloadId: id)
        try await until("seeding stopped") { await second.torrentStatus(downloadId: id) == nil }
        #expect(await second.torrentPieces(downloadId: id).isEmpty, "none outside the session")

        // Out of the session: its files from the metadata, all of them in.
        let details = try #require(await second.torrentDetails(downloadId: id))
        #expect(details.status == nil && details.peers.isEmpty && details.pieces.isEmpty)
        #expect(details.files.filter { !$0.isPad }.map(\.path).sorted() == ["relaunch/one.bin", "relaunch/two.bin"])
        #expect(details.files.allSatisfy { $0.isPad || $0.done == $0.size })
        await #expect(throws: TorrentError.self, "a finished torrent keeps what it has") {
            try await second.setTorrentFilePriorities(downloadId: id, details.files.map { _ in 4 })
        }
        let elsewhere = root.appendingPathComponent("elsewhere")
        try await second.moveTorrent(downloadId: id, to: elsewhere.path)
        #expect(try repo.list().first?.outputPath == elsewhere.appendingPathComponent("relaunch").path)
        try expectSameFiles(swarm, in: elsewhere)

        await second.discardData(downloadId: id)
        #expect(try repo.torrentState(id: id) == nil)
        try expectSameFiles(swarm, in: elsewhere)
    }

    /// A feed's torrents start once: a magnet link is found again by its
    /// link while it waits for its metadata and by its info-hash after, and a
    /// .torrent file by its info-hash at once.
    @Test func feedTorrentsStartOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = try await swarm(name: "feed", files: ["one.bin": 1 << 20])
        let other = try await swarm(name: "listed", single: 256 << 10)
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = DownloadManager(
            ytdlpURL: URL(fileURLWithPath: "/usr/bin/false"), ffmpegURL: nil, downloadRepo: repo,
            partialsDirectory: root.appendingPathComponent("partials"), torrentSettings: Self.loopback(),
            torrentBackend: LibtorrentBackend()
        )
        defer { Task { await manager.shutdown() } }

        let magnet = try #require(TorrentInfo.magnetLink(for: feed.metadata)) + "&x.pe=127.0.0.1:\(feed.port)"
        let id = try #require(try await manager.startFeedTorrent(magnet, title: "From a feed", outputDir: outputDir.path))
        #expect(try await manager.startFeedTorrent(magnet, title: "Again", outputDir: outputDir.path) == nil)
        try await until("completed", timeout: .seconds(30)) { try repo.status(id: id) == .completed }
        try expectSameFiles(feed)
        let bare = try #require(TorrentInfo.magnetLink(for: feed.metadata))
        #expect(try await manager.startFeedTorrent(bare, title: "Same hash", outputDir: outputDir.path) == nil)

        let server = try TestHTTPServer(body: other.metadata)
        defer { server.stop() }
        let link = "http://127.0.0.1:\(server.port)/listed.torrent"
        let listed = try #require(try await manager.startFeedTorrent(link, title: "listed", outputDir: outputDir.path))
        #expect(try repo.torrentState(id: listed)?.infoHash == other.info.infoHash)
        #expect(try await manager.startFeedTorrent(link, title: "listed", outputDir: outputDir.path) == nil)
        await #expect(throws: TorrentError.self) {
            try await manager.startFeedTorrent("magnet:?dn=nothing", title: "x", outputDir: outputDir.path)
        }
        #expect(try repo.list().count == 2)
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

        // The same files where it downloaded, one still under its partial
        // name, a note the user added to its folder, a file beside it, and
        // libtorrent's part file.
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: top, to: outputDir.appendingPathComponent("set"))
        try FileManager.default.moveItem(
            at: outputDir.appendingPathComponent("set/sub/b.bin"),
            to: outputDir.appendingPathComponent("set/sub/b.bin.fetchlydownload")
        )
        try Data("mine".utf8).write(to: outputDir.appendingPathComponent("set/note.txt"))
        try Data("other".utf8).write(to: outputDir.appendingPathComponent("other.txt"))
        try Data(count: 10).write(to: outputDir.appendingPathComponent("." + info.infoHash + ".parts"))

        TorrentEngine.removeFiles(of: info, in: outputDir.path)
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

    @Test func trackersReadAndWriteAsTextWithTiers() throws {
        let text = "udp://a.example:80\nhttp://b.example/announce\n\n\n https://c.example/announce \nudp://a.example:80\n"
        let parsed = try TrackerList.parse(text)
        #expect(parsed.map(\.url) == ["udp://a.example:80", "http://b.example/announce", "https://c.example/announce"])
        #expect(parsed.map(\.tier) == [0, 0, 1])
        let trackers = parsed.map {
            TorrentTracker(url: $0.url, tier: $0.tier, state: .idle, message: nil, seeds: nil, peers: nil, nextAnnounce: nil)
        }
        #expect(TrackerList.text(trackers) == "udp://a.example:80\nhttp://b.example/announce\n\nhttps://c.example/announce")
        #expect(try TrackerList.parse("").isEmpty)
        #expect(throws: TorrentError.self) { try TrackerList.parse("udp://ok.example:1\nnot a tracker") }
        #expect(throws: TorrentError.self) { try TrackerList.parse("ftp://a.example/announce") }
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
        let offer = try TorrentOffer(metadata: metadata, backend: LibtorrentBackend())
        #expect(offer.magnet == magnet && offer.info == info)
        #expect(try TorrentInfo.parse(TorrentInfo.create(path: file.path, isPrivate: true)).isPrivate)
    }

    // MARK: - Making torrents, filters, partial names

    /// A folder becomes a torrent with its trackers, web seeds, comment,
    /// creator and piece size; Finder's own files stay out. Progress climbs
    /// to the end, and stopping throws.
    @Test func aTorrentIsMadeWithItsTrackersAndCanBeStopped() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let top = source.appendingPathComponent("made")
        try FileManager.default.createDirectory(at: top.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Self.bytes(1 << 20).write(to: top.appendingPathComponent("a.bin"))
        try Self.bytes(300_000).write(to: top.appendingPathComponent("sub/b.bin"))
        try Data("finder".utf8).write(to: top.appendingPathComponent(".DS_Store"))
        try Data("finder".utf8).write(to: top.appendingPathComponent("sub/._b.bin"))
        let params = TorrentCreateParams(
            path: top.path,
            trackers: [
                TorrentTrackerEntry(url: "udp://tracker.example:6969/announce", tier: 0),
                TorrentTrackerEntry(url: "https://tracker.example/announce", tier: 1),
            ],
            webSeeds: ["https://files.example/"], comment: "Made-up files", creator: "Fetchly test",
            isPrivate: true, pieceSize: 16 << 10
        )
        var seen: [Double] = []
        let data = try TorrentInfo.create(params) { seen.append($0); return true }
        let info = try TorrentInfo.parse(data)
        #expect(info.name == "made" && info.isPrivate)
        #expect(info.files.filter { !$0.isPad }.map(\.path).sorted() == ["made/a.bin", "made/sub/b.bin"])
        #expect(seen.count > 10 && seen == seen.sorted() && seen.last == 1)
        for text in [
            "udp://tracker.example:6969/announce", "https://tracker.example/announce", "https://files.example/",
            "Made-up files", "Fetchly test", "12:piece lengthi16384e",
        ] {
            #expect(data.range(of: Data(text.utf8)) != nil, "\(text) is in the torrent")
        }
        #expect(throws: TorrentError.cancelled) { try TorrentInfo.create(params) { _ in false } }

        // The service makes the same torrent.
        let backend = ServiceTorrentBackend(transport: LocalTransport())
        var serviceSeen: [Double] = []
        let made = try backend.createTorrent(params) { serviceSeen.append($0); return true }
        #expect(try TorrentInfo.parse(made).infoHash == info.infoHash)
        #expect(serviceSeen.allSatisfy { (0...1).contains($0) })
    }

    /// Stopping partway used to free the list of files while the disk threads
    /// still read it, which brought the torrent engine down.
    @Test func stoppingAFolderOfManyFilesIsSafe() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let content = Self.bytes(20_000)
        for i in 0..<2000 {
            try content.write(to: source.appendingPathComponent("a-rather-long-file-name-number-\(i).bin"))
        }
        let params = TorrentCreateParams(path: source.path, pieceSize: 16 << 10)
        // Several at a time: the disk threads are late more often on a busy Mac.
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<30 {
                var pieces = 0
                #expect(throws: TorrentError.cancelled) {
                    try TorrentInfo.create(params) { _ in
                        pieces += 1
                        return pieces < 20
                    }
                }
                #expect(pieces == 20)
            }
        }
    }

    /// The service stops making a torrent when asked, and answers other
    /// requests while it works.
    @Test func theServiceStopsMakingATorrentWhenAsked() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("big.bin")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 64 << 20)
        try handle.close()
        let handler = TorrentServiceHandler()
        let job = 42
        let reply = OSAllocatedUnfairLock<TorrentServiceReply?>(initialState: nil)
        let request = TorrentServiceRequest.create(TorrentCreateParams(path: file.path, pieceSize: 16 << 10), job: job)
        DispatchQueue.global().async {
            let answer = handler.handle(request)
            reply.withLock { $0 = answer }
        }
        let deadline = Date().addingTimeInterval(30)
        while reply.withLock({ $0 }) == nil, Date() < deadline {
            _ = handler.handle(.cancelCreate(job: job))
            Thread.sleep(forTimeInterval: 0.001)
        }
        guard case .failed(let message)? = reply.withLock({ $0 }) else {
            Issue.record("expected the work to stop, got \(String(describing: reply.withLock { $0 }))")
            return
        }
        #expect(message == "\(TorrentError.cancelled)")
        guard case .fraction = handler.handle(.createProgress(job: job)) else {
            Issue.record("progress of an ended job still answers")
            return
        }
    }

    /// With partial names on, a file still downloading is
    /// "<name>.fetchlydownload" and gets its own name once complete. Added
    /// again, from its resume data or as a new torrent, it keeps its name
    /// and seeds.
    @Test func unfinishedFilesCarryTheirOwnExtension() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "set", files: ["a.bin": 2 << 20, "b.bin": 16 << 10], upload: 512 << 10)
        var settings = Self.loopback(ratio: 0)
        settings.partialExtension = true
        let harness = try harness(swarm, storeMetadata: true, settings: settings)
        let partial = outputDir.appendingPathComponent("set/a.bin.fetchlydownload")
        let whole = outputDir.appendingPathComponent("set/a.bin")

        try await harness.engine.start(harness.job)
        try await until("a part arrived under the partial name") {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            return FileManager.default.fileExists(atPath: partial.path)
        }
        #expect(!FileManager.default.fileExists(atPath: whole.path))
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("set").path))
        try await until("the names came back") { !FileManager.default.fileExists(atPath: partial.path) }
        try expectSameFiles(swarm)
        let names = try FileManager.default.contentsOfDirectory(atPath: outputDir.appendingPathComponent("set").path)
        #expect(names.sorted() == ["a.bin", "b.bin"])

        let resume = try #require(try harness.repo.torrentState(id: harness.id)?.resumeData)
        for (number, params) in [
            TorrentAddParams(id: 1, savePath: outputDir.path, resume: resume),
            TorrentAddParams(id: 1, savePath: outputDir.path, torrent: swarm.metadata),
        ].enumerated() {
            let again = try #require(TorrentSession(settings: settings))
            try again.add(params)
            try await until("added again \(number) seeds") { again.status(id: 1)?.state == .seeding }
            let after = try FileManager.default.contentsOfDirectory(atPath: outputDir.appendingPathComponent("set").path)
            #expect(after.sorted() == ["a.bin", "b.bin"], "added again \(number)")
        }
    }

    /// A filter that holds the seeder's address keeps it out; without the
    /// filter the download finishes.
    @Test func anIPFilterKeepsBlockedPeersOut() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "f.bin", single: 256 << 10)
        let harness = try harness(swarm, storeMetadata: true, settings: Self.loopback(ratio: 0))
        await harness.engine.setIPFilter(IPFilterList.parse("127.0.0.0/8").filter)

        try await harness.engine.start(harness.job)
        for _ in 0..<15 {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            try await Task.sleep(for: .milliseconds(200))
        }
        #expect((await harness.engine.snapshot(id: harness.id)?.downloadedBytes ?? 0) == 0)
        #expect(await harness.log.first(where: Self.ended) == nil)

        await harness.engine.setIPFilter(.none)
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("f.bin").path))
        try expectSameFiles(swarm)
    }

    // MARK: - Service

    /// Through the same encoded requests as the app's torrent service: the
    /// torrent downloads, the inspector's details arrive, and .torrent files
    /// read the same.
    @Test func aTorrentDownloadsThroughTheService() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "set", files: ["a.bin": 2 << 20, "b.bin": 1 << 20], upload: 512 << 10)
        let backend = ServiceTorrentBackend(transport: LocalTransport())
        #expect(try backend.parse(swarm.metadata) == swarm.info)
        #expect(backend.magnetLink(for: swarm.metadata) == TorrentInfo.magnetLink(for: swarm.metadata))
        #expect(throws: TorrentError.self) { try backend.parse(Data("not a torrent".utf8)) }
        let harness = try harness(swarm, storeMetadata: true, settings: Self.loopback(ratio: 0), backend: backend)

        try await harness.engine.start(harness.job)
        try await until("the details arrived") {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            guard let details = await harness.engine.details(id: harness.id) else { return false }
            return details.files.count == 2 && !details.pieces.isEmpty && !details.peers.isEmpty
        }
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("set").path))
        try expectSameFiles(swarm)
        #expect(try harness.repo.torrentState(id: harness.id)?.resumeData != nil)
    }

    /// The service going away fails the download, not the app. The next
    /// start opens a new session and finishes with the same bytes.
    @Test func aLostServiceFailsTheTorrentAndANewSessionFinishesIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let swarm = try await swarm(name: "slow.bin", single: 4 << 20, upload: 1 << 20)
        let transport = LocalTransport()
        let harness = try harness(
            swarm, storeMetadata: true, settings: Self.loopback(ratio: 0), backend: ServiceTorrentBackend(transport: transport)
        )

        try await harness.engine.start(harness.job)
        try await until("a part arrived") {
            await harness.engine.connectPeer(id: harness.id, host: "127.0.0.1", port: swarm.port)
            return (await harness.engine.snapshot(id: harness.id)?.downloadedBytes ?? 0) > 1 << 20
        }
        transport.crash()
        let failed = await event(harness, swarm, Self.ended)
        #expect(failed == .failed(id: harness.id, message: "The torrent engine stopped unexpectedly"))
        #expect(await !harness.engine.hasSession)
        // A real crash drops the connections with the process; here the old
        // session closes on another queue, and the seeder takes one peer per
        // address.
        try await until("the seeder let the lost session go") { swarm.seeder.status(id: 1)?.peers == 0 }

        await harness.log.clear()
        try await harness.engine.start(harness.job)
        let end = await event(harness, swarm, Self.ended)
        #expect(end == .completed(id: harness.id, outputPath: outputDir.appendingPathComponent("slow.bin").path))
        try expectSameFiles(swarm)
    }
}

/// The torrent service in this process, behind the same encoding as XPC.
final class LocalTransport: TorrentServiceTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler = TorrentServiceHandler()
    private var restarts = 0

    var generation: Int {
        lock.withLock { restarts }
    }

    func send(_ request: Data) -> Data? {
        lock.withLock { handler }.handle(request)
    }

    /// As if the service crashed: its sessions are gone, and the next call
    /// reaches a new one.
    func crash() {
        let old = lock.withLock {
            defer {
                handler = TorrentServiceHandler()
                restarts += 1
            }
            return handler
        }
        old.closeAll()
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
