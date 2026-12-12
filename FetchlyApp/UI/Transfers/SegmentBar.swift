import FetchlyCore
import SwiftUI

/// The list's progress bar, drawn as the download arrives: a file's segments
/// where each connection writes, a torrent's pieces, or one run for the rest,
/// in the sky of the app's icon. A band sweeps across while the size is
/// not known.
struct SegmentBar: View {
    enum Fill {
        /// A file's byte ranges and how far each is written.
        case segments([Segment], total: Int64)
        /// The pieces a torrent has.
        case pieces([Bool])
        /// From 0 to 1.
        case fraction(Double)
        /// Bytes come in but nobody said how many.
        case unknown
    }

    let fill: Fill

    /// The icon's two colours, light on the left.
    static let sky = Gradient(colors: [
        Color(red: 0x67 / 255, green: 0xE8 / 255, blue: 0xF9 / 255),
        Color(red: 0x0E / 255, green: 0xA5 / 255, blue: 0xE9 / 255),
    ])

    var body: some View {
        Group {
            if case .unknown = fill {
                TimelineView(.animation) { timeline in
                    Canvas { context, size in
                        track(context, size)
                        // One sweep every 1.4 seconds.
                        let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        let band = size.width * 0.3
                        let rect = CGRect(x: phase * (size.width + band) - band, y: 0, width: band, height: size.height)
                        context.fill(Path(rect), with: shading(size))
                    }
                }
            } else {
                Canvas { context, size in
                    track(context, size)
                    draw(context, size)
                }
            }
        }
        .frame(height: 6)
        .clipShape(Capsule())
    }

    private func track(_ context: GraphicsContext, _ size: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.secondary.opacity(0.18)))
    }

    /// Across the whole bar, so a part shows the colour of where it is.
    private func shading(_ size: CGSize) -> GraphicsContext.Shading {
        .linearGradient(Self.sky, startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0))
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        var filled = Path()
        var seams = Path()
        switch fill {
        case .segments(let segments, let total):
            guard total > 0 else { return }
            let scale = size.width / CGFloat(total)
            for segment in segments {
                if segment.written > 0 {
                    filled.addRect(CGRect(
                        x: CGFloat(segment.start) * scale, y: 0,
                        width: max(1, CGFloat(segment.written) * scale), height: size.height
                    ))
                }
                // Where one segment begins: the bar reads as the pieces the
                // connections fill side by side.
                if segment.start > 0 {
                    seams.addRect(CGRect(x: CGFloat(segment.start) * scale, y: 0, width: 1, height: size.height))
                }
            }
        case .pieces(let pieces):
            guard !pieces.isEmpty else { return }
            // At most a column a point, each drawn if any of its pieces is in.
            let columns = max(1, min(pieces.count, Int(size.width)))
            let width = size.width / CGFloat(columns)
            for column in 0..<columns {
                let lower = column * pieces.count / columns
                let upper = max(lower + 1, (column + 1) * pieces.count / columns)
                if pieces[lower..<upper].contains(true) {
                    filled.addRect(CGRect(x: CGFloat(column) * width, y: 0, width: width + 0.5, height: size.height))
                }
            }
        case .fraction(let value):
            filled.addRect(CGRect(x: 0, y: 0, width: size.width * min(max(value, 0), 1), height: size.height))
        case .unknown:
            return
        }
        context.fill(filled, with: shading(size))
        context.fill(seams, with: .color(.black.opacity(0.25)))
    }
}
