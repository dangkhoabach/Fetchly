import FetchlyCore
import SwiftUI

/// What comes in and goes out over every download, read once a second by
/// whoever shows it: the top of the list and the menu bar panel.
@Observable
@MainActor
final class SpeedFigures {
    /// Bytes per second over the last minute, newest last.
    private(set) var history: [Double] = []
    private(set) var upload = 0
    /// Until the last running download is done; nil while none can tell.
    private(set) var secondsLeft: Int?

    var speed: Double { history.last ?? 0 }

    /// "3 downloading · done in about 12 minutes".
    func status(active: Int) -> String {
        let count = t("statusBar.active", ["count": "\(active)"])
        guard let secondsLeft else { return count }
        return count + " · " + TimeText.doneIn(secondsLeft)
    }

    func follow() async {
        while !Task.isCancelled {
            let fresh = await AppServices.downloadManager.totalSpeedHistory()
            if fresh != history { history = fresh }
            let rate = await AppServices.downloadManager.torrentUploadRate()
            if rate != upload { upload = rate }
            let progress = DownloadEventCenter.shared.progressById
            let left = DownloadListStore.shared.transferring.compactMap { $0.id.flatMap { progress[$0]?.secondsLeft } }.max()
            if left != secondsLeft { secondsLeft = left }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// The top of the list: the speed of everything together, when it will be
/// done, and the last minute of it as a line.
struct SpeedHero: View {
    @State private var figures = SpeedFigures()
    /// Room left where files are saved.
    @State private var free: Int64?
    @Environment(\.isWindowVisible) private var isWindowVisible
    private var active: Int { DownloadListStore.shared.transferring.count }

    var body: some View {
        ZStack(alignment: .top) {
            if active > 0 {
                SpeedLine(values: figures.history)
                    .padding(.top, 78)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .top, spacing: 14) {
                    if active > 0 {
                        SpeedNumber(bytesPerSecond: figures.speed, size: 40)
                    } else {
                        Text(t("transfers.empty.downloading")).font(.system(size: 20, weight: .bold)).foregroundStyle(Theme.text)
                            .minimumScaleFactor(0.7)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 16) {
                        fact("arrow.up", Figures.speed(Double(figures.upload)), t("statusBar.upload"))
                        if let free {
                            fact("internaldrive", t("statusBar.free", ["size": Figures.size(free)]), nil)
                        }
                    }
                    .padding(.top, 4)
                }
                Text(active > 0 ? status : waiting).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 20)
            .padding(.top, 12)
        }
        .frame(height: active > 0 ? 130 : 68, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .card()
        .task(id: isWindowVisible) {
            guard isWindowVisible else { return }
            await figures.follow()
        }
        // Read when the window comes into view, when a download ends and now
        // and then between; the queue checks the disk by itself.
        .task(id: FreeSpaceMoment(isVisible: isWindowVisible, finished: TransfersViewModel.shared.count(.finished))) {
            guard isWindowVisible else { return }
            while !Task.isCancelled {
                free = DownloadManager.volumeFreeSpace(AppSettings.ensureOutputDir())
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private struct FreeSpaceMoment: Equatable {
        let isVisible: Bool
        let finished: Int
    }

    private var status: String { figures.status(active: active) }

    private var waiting: String {
        let count = TransfersViewModel.shared.count(.waiting)
        return count > 0 ? t("hero.waiting", ["count": "\(count)"]) : t("hero.idle")
    }

    private func fact(_ symbol: String, _ value: String, _ name: String?) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.tertiary)
            Text(value).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.secondary).monospacedDigit()
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name ?? value)
        .accessibilityValue(name == nil ? "" : value)
    }
}

/// A speed in large figures, its unit small beside it.
struct SpeedNumber: View {
    let bytesPerSecond: Double
    let size: CGFloat

    var body: some View {
        let parts = Figures.speedParts(bytesPerSecond)
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: parts.value).font(.system(size: size, weight: .bold)).foregroundStyle(Theme.text)
            Text(verbatim: parts.unit).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(Theme.tertiary)
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(t("statusBar.download"))
        .accessibilityValue(parts.value + " " + parts.unit)
    }
}

/// The last minute of speed, newest at the right edge.
struct SpeedLine: View {
    let values: [Double]

    var body: some View {
        Canvas { context, size in
            let shown = values.suffix(DownloadManager.historyLength)
            guard shown.count > 1, let top = shown.max(), top > 0 else { return }
            let step = size.width / CGFloat(DownloadManager.historyLength - 1)
            let points = shown.enumerated().map { index, value in
                CGPoint(
                    x: size.width - CGFloat(shown.count - 1 - index) * step,
                    // The line's own thickness stays inside at the top.
                    y: size.height - (size.height - 4) * CGFloat(value / top) * 0.92 - 1
                )
            }
            var line = Path()
            line.addLines(points)
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: points[0].x, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(Theme.accent.opacity(0.16)))
            context.stroke(line, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
    }
}

/// Time left in words.
@MainActor
enum TimeText {
    /// "1 min 24 s", "35 s", "2 h 10 min".
    static func short(_ seconds: Int) -> String {
        if seconds < 60 { return t("time.seconds", ["s": "\(seconds)"]) }
        if seconds < 3600 { return t("time.minutes", ["m": "\(seconds / 60)", "s": "\(seconds % 60)"]) }
        if seconds < 86400 { return t("time.hours", ["h": "\(seconds / 3600)", "m": "\(seconds / 60 % 60)"]) }
        return t("time.days", ["d": "\(seconds / 86400)", "h": "\(seconds / 3600 % 24)"])
    }

    /// "done in about 12 minutes", without seconds that change all the time.
    static func doneIn(_ seconds: Int) -> String {
        if seconds < 60 { return t("time.doneSoon") }
        if seconds < 3570 {
            let minutes = Int((Double(seconds) / 60).rounded())
            return t(minutes == 1 ? "time.doneInMinute" : "time.doneInMinutes", ["count": "\(minutes)"])
        }
        return t("time.doneIn", ["time": short(seconds / 60 * 60)])
    }
}
