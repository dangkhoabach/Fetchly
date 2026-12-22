import FetchlyCore
import SwiftUI

/// A download as the blocks of its file: those on disk in the app's sky,
/// those arriving now bright, the rest still to come. A few lit blocks run
/// along it while the size is not known.
struct BlockGrid: View {
    enum Fill: Equatable {
        /// A file's byte ranges and how far each is written; `active` are the
        /// segments a connection is writing now.
        case segments([Segment], total: Int64, active: Set<Int>)
        /// The pieces a torrent has, and had when they were read before.
        case pieces([Bool], before: [Bool])
        /// From 0 to 1; `live` while data comes in.
        case fraction(Double, live: Bool)
        /// Bytes come in but nobody said how many, or the last work on a
        /// file that is all here.
        case unknown(complete: Bool)
    }

    let fill: Fill
    var rows = 2
    var blockSize = Self.blockSize
    static let blockSize = CGSize(width: 11, height: 9)
    static let gap: CGFloat = 2.5

    @State private var width: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isWindowVisible) private var isWindowVisible

    /// As many as fit; each then takes its share of the width.
    private var columns: Int { max(0, Int((width + Self.gap) / (blockSize.width + Self.gap))) }
    private var height: CGFloat { CGFloat(rows) * (blockSize.height + Self.gap) - Self.gap }

    var body: some View {
        Group {
            switch fill {
            case .segments(let segments, let total, let active):
                canvas(BlockMap.segments(segments, total: total, active: active, count: columns * rows).blocks)
            case .pieces(let pieces, let before):
                canvas(BlockMap.pieces(pieces, before: before, count: columns * rows).blocks)
            case .fraction(let value, let live):
                canvas(BlockMap.fraction(value, live: live, count: columns * rows).blocks)
            case .unknown(let complete):
                if reduceMotion {
                    canvas(Self.running(at: nil, columns: columns, rows: rows, complete: complete))
                } else {
                    // Block by block, ten times a second: a smooth sweep would
                    // redraw with every frame of the display for nothing.
                    TimelineView(.animation(minimumInterval: 0.1, paused: !isWindowVisible)) { timeline in
                        let step = Int(timeline.date.timeIntervalSinceReferenceDate * 10)
                        canvas(Self.running(at: step, columns: columns, rows: rows, complete: complete))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private func canvas(_ blocks: [UInt8]) -> some View {
        BlockCanvas(blocks: blocks, columns: columns, rows: rows).equatable()
    }

    /// Four lit columns, `step` places along; without a step, a pattern that
    /// stands still.
    private static func running(at step: Int?, columns: Int, rows: Int, complete: Bool) -> [UInt8] {
        guard columns > 0 else { return [] }
        let rest = complete ? BlockMap.full : BlockMap.empty
        return (0..<columns * rows).map { block in
            let column = block % columns
            guard let step else { return column % 4 == 0 ? BlockMap.live : rest }
            return (step - column + columns) % columns < 4 ? BlockMap.live : rest
        }
    }
}

/// Draws the blocks. Compared before it draws, so a download that reports
/// four times a second is drawn only when one of its blocks changed.
private struct BlockCanvas: View, Equatable {
    let blocks: [UInt8]
    let columns: Int
    let rows: Int

    var body: some View {
        Canvas { context, size in
            guard columns > 0, blocks.count == columns * rows else { return }
            let gap = BlockGrid.gap
            let block = CGSize(
                width: (size.width - gap * CGFloat(columns - 1)) / CGFloat(columns),
                height: (size.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
            )
            // One path for each value, so a grid is six fills at most.
            var paths = [Path](repeating: Path(), count: Int(BlockMap.live) + 1)
            for (index, value) in blocks.enumerated() {
                let origin = CGPoint(
                    x: CGFloat(index % columns) * (block.width + gap), y: CGFloat(index / columns) * (block.height + gap)
                )
                paths[Int(value)].addRoundedRect(in: CGRect(origin: origin, size: block), cornerSize: CGSize(width: 2.5, height: 2.5))
            }
            for value in BlockMap.empty...BlockMap.live where !paths[Int(value)].isEmpty {
                if value == BlockMap.live {
                    context.fill(paths[Int(value)], with: .color(Theme.blockLive))
                } else {
                    if value < BlockMap.full { context.fill(paths[Int(value)], with: .color(Theme.blockEmpty)) }
                    if value > BlockMap.empty {
                        context.fill(paths[Int(value)], with: .color(Theme.fill.opacity(Double(value) / Double(BlockMap.full))))
                    }
                }
            }
        }
    }
}
