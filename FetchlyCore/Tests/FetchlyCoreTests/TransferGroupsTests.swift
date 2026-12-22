import Foundation
import Testing
@testable import FetchlyCore

struct TransferGroupsTests {
    private func row(_ id: Int64, _ status: DownloadStatus, done: Date? = nil) -> Download {
        Download(id: id, url: "https://example.com/\(id)", title: "\(id)", formatSelector: "", outputDir: "", status: status,
                 createdAt: Date(timeIntervalSince1970: 0), completedAt: done)
    }

    @Test func everyStatusHasItsGroup() {
        let rows = [
            row(1, .downloading), row(2, .paused), row(3, .finishing), row(4, .queued), row(5, .error), row(6, .canceled),
            row(7, .completed), row(8, .completed),
        ]
        let groups = TransferGroups(rows, seeding: [8])
        #expect(groups.running.map(\.id) == [1, 2, 3])
        #expect(groups.waiting.map(\.id) == [4])
        #expect(groups.failed.map(\.id) == [5, 6])
        #expect(groups.finished.map(\.id) == [7])
        #expect(groups.seeding.map(\.id) == [8])
        #expect(!groups.isEmpty)
        #expect(TransferGroups([], seeding: [8]).isEmpty)
        // Among the finished ones, a seeding torrent is one of them.
        #expect(TransferGroups(rows, seeding: [8], seedingApart: false).finished.map(\.id) == [7, 8])
    }

    @Test func finishedToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Ho_Chi_Minh"))
        let noon = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 12)))
        let groups = TransferGroups([
            row(1, .completed, done: noon.addingTimeInterval(-3600)),
            row(2, .completed, done: noon.addingTimeInterval(-13 * 3600)),
            row(3, .completed),
        ], seeding: [])
        #expect(groups.finished(on: noon, calendar: calendar).map(\.id) == [1])

        // The latest first, whatever order the rows were added in.
        let mixed = TransferGroups([
            row(1, .completed, done: noon.addingTimeInterval(-7200)),
            row(2, .completed, done: noon),
            row(3, .completed, done: noon.addingTimeInterval(-3600)),
        ], seeding: [])
        #expect(mixed.finished.map(\.id) == [2, 3, 1])
    }

    /// Two rows, then a grid of five in three columns: places 2 3 4 / 5 6.
    @Test(arguments: [
        (SelectionMove.down, 0, 1), (.down, 1, 2), (.down, 2, 5), (.down, 3, 6), (.down, 4, 6), (.down, 5, nil), (.down, 6, nil),
        (.up, 0, nil), (.up, 1, 0), (.up, 2, 1), (.up, 4, 1), (.up, 6, 3),
        (.left, 1, nil), (.left, 2, nil), (.left, 5, 4), (.right, 0, nil), (.right, 4, 5), (.right, 6, nil),
    ] as [(SelectionMove, Int, Int?)])
    func arrowKeys(move: SelectionMove, from: Int, to: Int?) {
        #expect(move.from(from, list: 2, grid: 5, columns: 3) == to)
    }

    @Test func arrowKeysWithoutAListOrAGrid() {
        #expect(SelectionMove.up.from(0, list: 0, grid: 4, columns: 2) == nil)
        #expect(SelectionMove.down.from(1, list: 2, grid: 0, columns: 2) == nil)
        #expect(SelectionMove.down.from(0, list: 0, grid: 0, columns: 2) == nil)
    }
}
