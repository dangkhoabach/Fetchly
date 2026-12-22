import Foundation

/// Sizes and speeds as the app shows them: decimal units, as Finder counts,
/// with no more digits than can be read at a glance.
public enum Figures {
    private static let units = ["B", "KB", "MB", "GB", "TB"]

    /// "8.1 MB", "412 MB", "1.09 GB".
    public static func size(_ bytes: Double) -> String {
        let (value, unit) = scaled(bytes)
        let digits = switch unit {
        case 0, 1: 0
        case 2: value < 9.95 ? 1 : 0
        default: value < 9.995 ? 2 : value < 99.95 ? 1 : 0
        }
        return String(format: "%.\(digits)f", value) + " " + units[unit]
    }

    public static func size(_ bytes: Int64) -> String { size(Double(bytes)) }

    /// The number and its unit apart, for the large one at the top of the list.
    public static func speedParts(_ bytesPerSecond: Double) -> (value: String, unit: String) {
        let (value, unit) = scaled(bytesPerSecond)
        return (String(format: unit >= 2 && value < 99.95 ? "%.1f" : "%.0f", value), units[unit] + "/s")
    }

    /// "8.4 MB/s", "310 KB/s".
    public static func speed(_ bytesPerSecond: Double) -> String {
        let parts = speedParts(bytesPerSecond)
        return parts.value + " " + parts.unit
    }

    /// A value beside an axis, without the digits a round one doesn't need:
    /// "8 GB", "2.5 MB".
    public static func tick(_ bytes: Double) -> String {
        let (value, unit) = scaled(bytes)
        return String(format: "%.4g", value) + " " + units[unit]
    }

    /// Round axis values for byte amounts, in steps of 1, 2 or 5 of a unit, so
    /// labels read "50 MB". Starts at 0 and ends at or above `maximum`.
    public static func ticks(upTo maximum: Double, count: Int) -> [Double] {
        guard maximum > 0, count > 0 else { return [0, 1000] }
        let rough = max(1, maximum / Double(count))
        var magnitude = 1.0
        while magnitude * 10 <= rough { magnitude *= 10 }
        let step = ([1.0, 2, 5, 10].first { $0 * magnitude >= rough } ?? 10) * magnitude
        return (0...max(1, Int((maximum / step).rounded(.up)))).map { Double($0) * step }
    }

    private static func scaled(_ bytes: Double) -> (value: Double, unit: Int) {
        var value = max(0, bytes)
        var unit = 0
        // 999.6 KB would read as "1000 KB".
        while value >= 999.5, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        return (value, unit)
    }
}

extension DownloadProgress {
    /// The speed an engine wrote as text ("4.36MiB/s"), in bytes per second;
    /// nil when there is none.
    public var bytesPerSecond: Double? {
        let text = speed.trimmingCharacters(in: .whitespaces)
        let digits = text.prefix { $0.isNumber || $0 == "." }
        guard let value = Double(digits) else { return nil }
        let unit = text.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        let powers: [(String, Double)] = [
            ("KiB", 0x1p10), ("MiB", 0x1p20), ("GiB", 0x1p30), ("TiB", 0x1p40), ("KB", 1e3), ("MB", 1e6), ("GB", 1e9), ("B", 1),
        ]
        return powers.first { unit.hasPrefix($0.0) }.map { value * $0.1 }
    }

    /// The time left an engine wrote as text ("01:05", "2:10:00"), in
    /// seconds; nil when it doesn't know.
    public var secondsLeft: Int? {
        let parts = eta.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard (2...3).contains(parts.count), parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }
}
