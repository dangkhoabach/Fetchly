import Foundation

/// One byte range of a file, fetched by one connection at a time.
public struct Segment: Codable, Equatable, Sendable {
    /// Position in the transfer's segment list, stable for its lifetime.
    public var index: Int
    public var start: Int64
    /// Inclusive. Moves down when the segment is split.
    public var end: Int64
    /// The first byte not yet written; `start` when nothing is.
    public var next: Int64

    public init(index: Int, start: Int64, end: Int64, next: Int64? = nil) {
        self.index = index
        self.start = start
        self.end = end
        self.next = next ?? start
    }

    /// `end` is `Int64.max` while the size of the file is unknown.
    public var remaining: Int64 { end == .max ? .max : max(0, end - next + 1) }
    public var isDone: Bool { next > end }
    public var written: Int64 { next - start }
}

/// How a file is cut into segments and how free connections get more work.
/// Pure, so every rule is checked by table tests.
enum SegmentPlanner {
    /// A segment is only split while both halves would be at least this big:
    /// below it, a new connection costs more than it gains.
    static let minimumSplit: Int64 = 4 << 20

    /// Up to `connections` equal segments, fewer when the file is too small
    /// for each to be worth a connection. A file of unknown or zero size is
    /// not planned here.
    static func initial(total: Int64, connections: Int, minimumSize: Int64 = minimumSplit) -> [Segment] {
        guard total > 0 else { return [] }
        let count = max(1, min(connections, Int(total / max(1, minimumSize))))
        let size = total / Int64(count)
        return (0..<count).map { index in
            let start = Int64(index) * size
            let end = index == count - 1 ? total - 1 : start + size - 1
            return Segment(index: index, start: start, end: end)
        }
    }

    /// Work for a free connection. First a segment nobody is working on (left
    /// by a connection that failed, or from before a pause); otherwise the
    /// back half of the segment with the most bytes left, whose connection
    /// then stops at the new end. Nil when nothing is worth starting.
    static func nextWork(segments: inout [Segment], busy: Set<Int>, minimumSplit: Int64 = minimumSplit) -> Int? {
        if let idle = segments.first(where: { !$0.isDone && !busy.contains($0.index) }) {
            return idle.index
        }
        guard let largest = segments.filter({ busy.contains($0.index) && !$0.isDone }).max(by: { $0.remaining < $1.remaining }),
              largest.remaining >= 2 * minimumSplit
        else { return nil }
        let middle = largest.next + largest.remaining / 2
        let piece = Segment(index: segments.count, start: middle, end: largest.end)
        segments[largest.index].end = middle - 1
        segments.append(piece)
        return piece.index
    }

    static func written(_ segments: [Segment]) -> Int64 {
        segments.reduce(0) { $0 + $1.written }
    }
}
