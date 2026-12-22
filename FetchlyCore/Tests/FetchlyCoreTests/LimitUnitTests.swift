import Foundation
import Testing
@testable import FetchlyCore

struct LimitUnitTests {
    private let kilobytes = LimitUnit.kilobytesPerSecond, megabytes = LimitUnit.megabytesPerSecond, gigabytes = LimitUnit.gigabytes

    // MARK: - What older versions saved

    @Test func anOlderCountKeepsItsBytes() {
        #expect(kilobytes.saved(bytes: nil, olderCount: 500) == 512_000)
        #expect(megabytes.saved(bytes: nil, olderCount: 5) == 5_242_880)
        #expect(gigabytes.saved(bytes: nil, olderCount: 1) == 1_073_741_824)
        #expect(megabytes.saved(bytes: nil, olderCount: 0) == nil)
    }

    /// Saved again by this version, an older limit is the same one for ever.
    @Test(arguments: [1, 2, 5, 10, 20, 50])
    func anOlderLimitSurvivesBeingSaved(count: Int) {
        for unit in [kilobytes, megabytes, gigabytes] {
            let limit = unit.saved(bytes: nil, olderCount: count)
            #expect(unit.olderCount(limit) == count)
            #expect(unit.saved(bytes: limit, olderCount: unit.olderCount(limit)) == limit)
        }
    }

    @Test(arguments: [1, 2, 5, 10, 20, 50])
    func aRoundLimitSurvivesBeingSaved(count: Int) {
        for unit in [kilobytes, megabytes, gigabytes] {
            let limit = Int64(count) * unit.bytes
            #expect(unit.saved(bytes: limit, olderCount: unit.olderCount(limit)) == limit)
        }
    }

    @Test func aCountChangedByAnOlderVersionWins() {
        // 5 MB/s picked here, then 10 there; then no limit there.
        #expect(megabytes.saved(bytes: 5_000_000, olderCount: 10) == 10 << 20)
        #expect(megabytes.saved(bytes: 5_000_000, olderCount: 0) == nil)
    }

    @Test func noLimitIsSavedAsNone() {
        #expect(megabytes.olderCount(nil) == 0)
        #expect(megabytes.saved(bytes: nil, olderCount: megabytes.olderCount(nil)) == nil)
        // A small one is still a limit for an older version.
        #expect(megabytes.olderCount(100_000) == 1)
    }

    // MARK: - Menus

    @Test func anOlderLimitIsAChoiceOfItsOwn() {
        #expect(megabytes.choices([1, 5], saved: nil) == [1_000_000, 5_000_000])
        #expect(megabytes.choices([1, 5], saved: 5_000_000) == [1_000_000, 5_000_000])
        #expect(megabytes.choices([1, 5, 10], saved: 5 << 20) == [1_000_000, 5_000_000, 5_242_880, 10_000_000])
    }

    @Test func labels() {
        #expect([1_000_000, 10_000_000, 50_000_000].map(megabytes.label) == ["1 MB/s", "10 MB/s", "50 MB/s"])
        #expect([1 << 20, 2 << 20, 5 << 20, 50 << 20].map(megabytes.label) == ["1.05 MB/s", "2.1 MB/s", "5.24 MB/s", "52.43 MB/s"])
        #expect([1_000_000_000, 1 << 30, 20 << 30].map(gigabytes.label) == ["1 GB", "1.07 GB", "21.47 GB"])
    }

    // MARK: - Number fields

    @Test func aFieldCountsAKilobyteAsAThousandBytes() {
        #expect(kilobytes.limit(500, was: nil) == 500_000)
        #expect(kilobytes.count(500_000) == 500)
        #expect(kilobytes.count(nil) == 0)
        #expect(kilobytes.count(0) == 0)
        // A limit under half a KB is still one.
        #expect(kilobytes.count(200) == 1)
        #expect(kilobytes.limit(0, was: 500_000) == nil)
        #expect(kilobytes.limit(-5, was: nil) == nil)
        #expect(kilobytes.limit(.max, was: nil) == 1_000_000_000_000)
    }

    /// Opening a sheet and saving it changes no limit set in units of 1024.
    @Test(arguments: [1, 3, 100, 500, 1000, 1024, 5120, 99_999] as [Int64])
    func anUntouchedFieldKeepsTheLimitToTheByte(older: Int64) {
        #expect(kilobytes.limit(kilobytes.count(older * 1024), was: older * 1024) == older * 1024)
    }

    @Test func aChangedFieldLeavesTheOlderLimit() {
        #expect(kilobytes.count(102_400) == 102)
        #expect(kilobytes.limit(100, was: 102_400) == 100_000)
    }
}
