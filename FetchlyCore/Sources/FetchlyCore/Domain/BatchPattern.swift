import Foundation

/// Number ranges in a batch line: `file[001-120].zip` stands for file001.zip
/// to file120.zip. A start written with leading zeros keeps that width;
/// several ranges in one line multiply.
public enum BatchPattern {
    /// More would freeze the list for no real use.
    public static let maxLinks = 10_000

    /// The links a line stands for, in order: the line itself when it has no
    /// range, nil when it would stand for more than `maxLinks`.
    public static func expand(_ line: String) -> [String]? {
        guard let match = line.firstMatch(of: /\[(\d+)-(\d+)\]/),
              let first = Int(match.1), let last = Int(match.2)
        else { return [line] }
        let width = match.1.hasPrefix("0") ? match.1.count : 0
        guard abs(last - first) < maxLinks else { return nil }
        let numbers = first <= last ? Array(first...last) : Array((last...first).reversed())
        let head = String(line[..<match.range.lowerBound])
        let tail = String(line[match.range.upperBound...])
        guard let tails = expand(tail), numbers.count * tails.count <= maxLinks else { return nil }
        return numbers.flatMap { number in
            let digits = String(number)
            let padded = String(repeating: "0", count: max(0, width - digits.count)) + digits
            return tails.map { head + padded + $0 }
        }
    }

    /// Every line of a batch, expanded, blank lines and repeats left out.
    /// Nil when the whole would be more than `maxLinks`.
    public static func links(in text: String) -> [String]? {
        var seen = Set<String>()
        var links: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let expanded = expand(trimmed) else { return nil }
            for link in expanded where seen.insert(link).inserted {
                links.append(link)
                if links.count > maxLinks { return nil }
            }
        }
        return links
    }
}
