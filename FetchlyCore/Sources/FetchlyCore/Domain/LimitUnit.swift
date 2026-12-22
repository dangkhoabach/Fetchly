import Foundation

/// The unit a limit is picked in, decimal like every other figure in the app.
/// Up to version 3.0.5 the same names stood for units of 1024 and some limits
/// were saved as a count of those. A limit is now kept in bytes, so one set
/// back then still holds to the byte: it only reads as 5.24 MB/s where it
/// read as 5.
public struct LimitUnit: Sendable {
    public static let kilobytesPerSecond = LimitUnit(bytes: 1000, olderBytes: 1 << 10, name: "KB/s")
    public static let megabytesPerSecond = LimitUnit(bytes: 1_000_000, olderBytes: 1 << 20, name: "MB/s")
    public static let gigabytes = LimitUnit(bytes: 1_000_000_000, olderBytes: 1 << 30, name: "GB")

    public let bytes: Int64
    /// What the unit was up to version 3.0.5.
    let olderBytes: Int64
    public let name: String

    // MARK: - Saving

    /// The count an older version reads, saved next to the bytes; 0 for no
    /// limit.
    public func olderCount(_ limit: Int64?) -> Int { Self.count(limit, of: olderBytes) }

    /// The limit saved as `bytes` and `olderCount`. When the two don't belong
    /// together an older version changed its count last, or there never were
    /// any bytes: the count is right then.
    public func saved(bytes: Int64?, olderCount count: Int) -> Int64? {
        if let bytes, olderCount(bytes) == count { return bytes }
        return count > 0 ? Int64(count) * olderBytes : nil
    }

    // MARK: - A menu

    /// The choices of a menu, with the limit already set among them when it
    /// is none of the round ones.
    public func choices(_ counts: [Int], saved: Int64?) -> [Int64] {
        let round = counts.map { Int64($0) * bytes }
        guard let saved, !round.contains(saved) else { return round }
        return (round + [saved]).sorted()
    }

    /// "5 MB/s", "5.24 MB/s": exact enough to tell those two apart.
    public func label(_ limit: Int64) -> String {
        var number = String(format: "%.2f", Double(limit) / Double(bytes))
        while number.hasSuffix("0") { number.removeLast() }
        if number.hasSuffix(".") { number.removeLast() }
        return number + " " + name
    }

    // MARK: - A number field

    /// What the field shows, where 0 is no limit. A limit never reads as 0.
    public func count(_ limit: Int64?) -> Int { Self.count(limit, of: bytes) }

    /// What the field sets. While it still shows the limit it was given, that
    /// one stays as it was, not rounded to whole units.
    public func limit(_ count: Int, was: Int64?) -> Int64? {
        guard count > 0 else { return nil }
        return count == self.count(was) ? was : Int64(min(count, 1_000_000_000)) * bytes
    }

    private static func count(_ limit: Int64?, of unit: Int64) -> Int {
        guard let limit, limit > 0 else { return 0 }
        return max(1, Int((Double(limit) / Double(unit)).rounded()))
    }
}
