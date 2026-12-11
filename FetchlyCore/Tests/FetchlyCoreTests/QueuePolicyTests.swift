import CryptoKit
import Foundation
import GRDB
import Testing
@testable import FetchlyCore

struct WeeklyWindowTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        return calendar
    }

    /// 2026-12-14 is a Monday (weekday 2).
    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    @Test func aDaySpanCoversItsHoursOnItsDays() {
        let window = WeeklyWindow(days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60)
        #expect(window.contains(date(14, 9), calendar: calendar))
        #expect(window.contains(date(14, 16, 59), calendar: calendar))
        #expect(!window.contains(date(14, 17), calendar: calendar))
        #expect(!window.contains(date(14, 8, 59), calendar: calendar))
        #expect(!window.contains(date(13, 10), calendar: calendar), "Sunday is not chosen")
    }

    @Test func aNightSpanRunsPastMidnightFromItsDays() {
        // Friday and Saturday nights, 23:00 to 07:00.
        let window = WeeklyWindow(days: [6, 7], start: 23 * 60, end: 7 * 60)
        #expect(window.contains(date(18, 23, 30), calendar: calendar), "Friday 23:30")
        #expect(window.contains(date(19, 6, 59), calendar: calendar), "Saturday morning, from Friday")
        #expect(window.contains(date(20, 3), calendar: calendar), "Sunday morning, from Saturday")
        #expect(!window.contains(date(21, 3), calendar: calendar), "Monday morning: Sunday isn't chosen")
        #expect(!window.contains(date(18, 22, 59), calendar: calendar))
    }

    @Test func theSameStartAndEndIsTheWholeDay() {
        let window = WeeklyWindow(days: [1, 7], start: 0, end: 0)
        #expect(window.contains(date(19, 0), calendar: calendar))
        #expect(window.contains(date(20, 23, 59), calendar: calendar))
        #expect(!window.contains(date(21, 12), calendar: calendar))
    }

    @Test func theNextChangeIsWhereItOpensOrCloses() {
        let window = WeeklyWindow(days: [2, 3, 4, 5, 6], start: 22 * 60, end: 6 * 60)
        #expect(window.nextChange(after: date(14, 12), calendar: calendar) == date(14, 22))
        #expect(window.nextChange(after: date(14, 23), calendar: calendar) == date(15, 6))
        // Friday night ends Saturday 06:00; the next start is Monday 22:00.
        #expect(window.nextChange(after: date(19, 6, 30), calendar: calendar) == date(21, 22))
        #expect(WeeklyWindow(start: 0, end: 0).nextChange(after: date(14, 12), calendar: calendar) == nil)
        #expect(WeeklyWindow(days: [], start: 60, end: 120).nextChange(after: date(14, 12), calendar: calendar) == nil)
    }
}

struct NetworkPolicyTests {
    @Test func eachConditionDoesWhatItIsSetTo() {
        let policy = NetworkPolicy(expensiveNetwork: .pause, lowDataMode: .slow, lowPowerMode: .nothing, lowBattery: .pause)
        let all = DeviceConditions(expensiveNetwork: true, lowDataMode: true, lowPowerMode: true, onBattery: true, batteryLevel: 15)
        let result = policy.evaluate(all)
        #expect(result.pause == [.expensiveNetwork, .lowBattery])
        #expect(result.slow == [.lowDataMode])
        #expect(policy.evaluate(DeviceConditions()) == ([], []))
    }

    @Test func lowBatteryOnlyCountsOnBatteryAtOrBelowTheLevel() {
        let policy = NetworkPolicy(lowBattery: .pause, batteryThreshold: 20)
        #expect(policy.evaluate(DeviceConditions(onBattery: true, batteryLevel: 20)).pause == [.lowBattery])
        #expect(policy.evaluate(DeviceConditions(onBattery: true, batteryLevel: 21)).pause.isEmpty)
        #expect(policy.evaluate(DeviceConditions(onBattery: false, batteryLevel: 5)).pause.isEmpty, "charging")
        #expect(policy.evaluate(DeviceConditions(onBattery: true, batteryLevel: nil)).pause.isEmpty)
    }
}

/// The queue held by the schedule, a network or power condition, or a full
/// disk: running downloads go back to the queue, nothing starts, and all of
/// it continues once nothing holds.
@Suite(.serialized)
struct QueueHoldTests {
    private let outputDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-hold-\(UUID().uuidString)", isDirectory: true)
    private let partials = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-hold-partials-\(UUID().uuidString)", isDirectory: true)

    private func manager(_ repo: DownloadRepository, freeSpace: @escaping @Sendable (String) -> Int64? = { _ in nil }) -> DownloadManager {
        DownloadManager(
            ytdlpURL: URL(fileURLWithPath: "/usr/bin/false"), ffmpegURL: nil, downloadRepo: repo,
            partialsDirectory: partials, userAgent: "Fetchly/test", httpConnections: 2, freeSpace: freeSpace
        )
    }

    private func request(_ url: URL, name: String) -> StartDownloadRequest {
        StartDownloadRequest(
            url: url.absoluteString, title: name, formatSelector: "", outputDir: outputDir.path, outputFormat: "",
            fileName: name
        )
    }

    private func waitFor(_ repo: DownloadRepository, _ id: Int64, _ status: DownloadStatus) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try repo.status(id: id) != status {
            guard ContinuousClock.now < deadline else {
                Issue.record("still \(String(describing: try repo.status(id: id))), expected \(status)")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func aHoldSendsRunningDownloadsBackToTheQueueAndTheEndContinuesThem() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20), behavior: .init(bytesPerSecond: 1 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url, name: "held.bin"), kind: .http)
        try await Task.sleep(for: .milliseconds(600))
        await manager.setHold(.schedule, true)
        try await waitFor(repo, id, .queued)
        let later = try await manager.start(request(server.url, name: "later.bin"), kind: .http)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try repo.status(id: later) == .queued, "nothing starts while held")
        #expect(await manager.currentHolds == [.schedule])

        await manager.setHold(.lowPowerMode, true)
        await manager.setHold(.schedule, false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try repo.status(id: id) == .queued, "another reason still holds")

        server.update { $0.bytesPerSecond = nil }
        await manager.setHold(.lowPowerMode, false)
        try await waitFor(repo, id, .completed)
        try await waitFor(repo, later, .completed)
        let path = try #require(try repo.list().first { $0.id == id }?.outputPath)
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
    }

    @Test func aPausedDownloadStaysPausedThroughAHold() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20), behavior: .init(bytesPerSecond: 1 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url, name: "mine.bin"), kind: .http)
        try await Task.sleep(for: .milliseconds(300))
        await manager.pause(downloadId: id)
        try await waitFor(repo, id, .paused)
        await manager.setHold(.schedule, true)
        await manager.setHold(.schedule, false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try repo.status(id: id) == .paused)
    }

    @Test func startNowRunsPastAHold() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 256 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        await manager.setHold(.expensiveNetwork, true)
        let id = try await manager.start(request(server.url, name: "now.bin"), kind: .http)
        #expect(try repo.status(id: id) == .queued)
        #expect(await manager.startNow(downloadId: id))
        try await waitFor(repo, id, .completed)
    }

    @Test func aDiskBelowTheMinimumHoldsTheQueueUntilThereIsRoom() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 256 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let free = Locked<Int64>(100 << 20)
        let manager = manager(repo) { _ in free.value }
        await manager.setMinimumFreeSpace(500 << 20)

        let id = try await manager.start(request(server.url, name: "big.bin"), kind: .http)
        #expect(try repo.status(id: id) == .queued, "checked before it starts")
        #expect(await manager.currentHolds == [.diskSpace])

        free.value = 1 << 30
        await manager.checkDiskSpace()
        try await waitFor(repo, id, .completed)
        #expect(await manager.currentHolds.isEmpty)
    }

    @Test func runningOutOfRoomWhileDownloadingHoldsTheQueue() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20), behavior: .init(bytesPerSecond: 1 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let free = Locked<Int64>(1 << 30)
        let manager = manager(repo) { _ in free.value }
        await manager.setMinimumFreeSpace(500 << 20)

        let id = try await manager.start(request(server.url, name: "filling.bin"), kind: .http)
        try await Task.sleep(for: .milliseconds(400))
        free.value = 100 << 20
        await manager.checkDiskSpace()
        try await waitFor(repo, id, .queued)
        #expect(await manager.currentHolds == [.diskSpace])

        await manager.setMinimumFreeSpace(nil)
        server.update { $0.bytesPerSecond = nil }
        try await waitFor(repo, id, .completed)
    }
}

/// A value shared with a `@Sendable` closure in a test.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
