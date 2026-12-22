import Foundation

/// A file as a row of blocks, for the download list's grid: how much of each
/// block is on disk and which ones data is arriving in. Pure, so every rule
/// is checked by table tests, and small to compare, so a grid is drawn again
/// only when a block changed.
public struct BlockMap: Equatable, Sendable {
    /// Nothing of the block is in.
    public static let empty: UInt8 = 0
    /// All of it is; the values between are quarters of it.
    public static let full: UInt8 = 4
    /// Data is arriving in it now.
    public static let live: UInt8 = 5

    /// One value per block, in the file's order.
    public let blocks: [UInt8]

    /// A file fetched in segments. `active` holds the segments a connection
    /// is writing now: the block each of them writes in is live.
    public static func segments(_ segments: [Segment], total: Int64, active: Set<Int>, count: Int) -> BlockMap {
        guard total > 0, count > 0 else { return BlockMap(blocks: []) }
        let size = Double(total) / Double(count)
        var covered = [Double](repeating: 0, count: count)
        for segment in segments where segment.written > 0 {
            let start = Double(segment.start)
            let end = min(Double(segment.next), Double(total))
            var block = min(count - 1, Int(start / size))
            while block < count, Double(block) * size < end {
                covered[block] += max(0, min(end, Double(block + 1) * size) - max(start, Double(block) * size))
                block += 1
            }
        }
        var blocks = covered.map { level($0 / size) }
        for segment in segments where active.contains(segment.index) && !segment.isDone {
            blocks[min(count - 1, Int(Double(segment.next) / size))] = live
        }
        return BlockMap(blocks: blocks)
    }

    /// A torrent, by the pieces it has. A block that gained a piece since
    /// `before`, the last map read, is live.
    public static func pieces(_ pieces: [Bool], before: [Bool] = [], count: Int) -> BlockMap {
        guard !pieces.isEmpty, count > 0 else { return BlockMap(blocks: []) }
        let comparable = before.count == pieces.count
        return BlockMap(blocks: (0..<count).map { block in
            let lower = block * pieces.count / count
            let upper = max(lower + 1, (block + 1) * pieces.count / count)
            var have = 0
            var gained = false
            for piece in lower..<upper where pieces[piece] {
                have += 1
                if comparable, !before[piece] { gained = true }
            }
            return gained ? live : level(Double(have) / Double(upper - lower))
        })
    }

    /// A download known only by how far it is, from 0 to 1.
    public static func fraction(_ value: Double, live arriving: Bool, count: Int) -> BlockMap {
        guard count > 0 else { return BlockMap(blocks: []) }
        let reached = min(max(value, 0), 1) * Double(count)
        return BlockMap(blocks: (0..<count).map { block in
            if arriving, reached < Double(count), block == Int(reached) { return live }
            return level(reached - Double(block))
        })
    }

    /// The share of a block that is in, as empty, quarters or full. A block
    /// with anything in it never reads as empty, nor one with a gap as full.
    private static func level(_ share: Double) -> UInt8 {
        if share >= 1 - 1e-6 { return full }
        if share <= 0 { return empty }
        return min(full - 1, 1 + UInt8(share * Double(full - 1)))
    }
}
