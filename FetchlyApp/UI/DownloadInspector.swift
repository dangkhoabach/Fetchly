import Charts
import FetchlyCore
import SwiftUI

/// The right-hand panel of Queue and Library: everything about the selected
/// download, its connections while it runs, and what happened to it.
struct DownloadInspector: View {
    let download: Download?
    @State private var tab: Tab = .overview

    enum Tab: Hashable { case overview, connections, log }

    var body: some View {
        Group {
            if let download, let id = download.id {
                InspectorContent(download: download, id: id, tab: $tab).id(id)
            } else {
                Text(t("inspector.none"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .inspectorColumnWidth(min: 260, ideal: 300, max: 440)
    }
}

private struct InspectorContent: View {
    let download: Download
    let id: Int64
    @Binding var tab: DownloadInspector.Tab

    @State private var request: StartDownloadRequest?
    @State private var snapshot: TransferSnapshot?
    /// Bytes per second of each segment over the last second.
    @State private var segmentSpeeds: [Int: Double] = [:]
    @State private var history: [Double] = []
    @State private var log: [ActivityEntry] = []

    private var isRunning: Bool { download.status == .downloading || download.status == .finishing }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: download.title.isEmpty ? download.url : download.title)
                .font(.headline)
                .lineLimit(3)
                .textSelection(.enabled)
            Picker(t("inspector.toggle"), selection: $tab) {
                Text(t("inspector.overview")).tag(DownloadInspector.Tab.overview)
                Text(t("inspector.connections")).tag(DownloadInspector.Tab.connections)
                Text(t("inspector.log")).tag(DownloadInspector.Tab.log)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case .overview: overview
                    case .connections: connections
                    case .log: logList
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .task(id: download.status) {
            request = try? AppServices.downloadRepo.request(id: id)
            log = (try? AppServices.downloadRepo.log(id: id)) ?? []
        }
        .task(id: isRunning) {
            guard isRunning else {
                snapshot = nil
                history = []
                segmentSpeeds = [:]
                return
            }
            await follow()
        }
    }

    /// Four times a second while it runs; the speeds and the log once a second.
    private func follow() async {
        var lastSecond: (at: ContinuousClock.Instant, next: [Int: Int64])?
        var tick = 0
        while !Task.isCancelled {
            snapshot = await AppServices.downloadManager.snapshot(downloadId: id)
            if tick % 4 == 0 {
                let now = ContinuousClock.now
                let next = Dictionary((snapshot?.segments ?? []).map { ($0.index, $0.next) }, uniquingKeysWith: { first, _ in first })
                if let lastSecond {
                    let seconds = max(0.001, (now - lastSecond.at) / .seconds(1))
                    segmentSpeeds = next.reduce(into: [:]) { speeds, item in
                        speeds[item.key] = Double(max(0, item.value - (lastSecond.next[item.key] ?? item.value))) / seconds
                    }
                }
                lastSecond = (now, next)
                history = await AppServices.downloadManager.speedHistory(downloadId: id)
                log = (try? AppServices.downloadRepo.log(id: id)) ?? log
            }
            tick += 1
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: - Overview

    @ViewBuilder
    private var overview: some View {
        if let snapshot, let total = snapshot.totalBytes, total > 0, !snapshot.segments.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("inspector.segmentMap")).font(.caption).foregroundStyle(.secondary)
                SegmentMap(segments: snapshot.segments, total: total)
            }
        }
        if !history.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("inspector.speed")).font(.caption).foregroundStyle(.secondary)
                SpeedChart(values: history).frame(height: 80)
            }
        }
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            field(t("inspector.status"), statusText)
            field(t("inspector.address"), download.url)
            if let referrer = request?.referrer, !referrer.isEmpty {
                field(t("inspector.referrer"), referrer)
            }
            field(
                download.outputPath == nil ? t("inspector.folder") : t("inspector.file"),
                (download.outputPath ?? request?.outputDir ?? download.outputDir) as String
            )
            if let size = sizeText { field(t("inspector.size"), size) }
            field(t("inspector.added"), download.createdAt.formatted(date: .abbreviated, time: .shortened))
            if let completedAt = download.completedAt {
                field(t("inspector.finished"), completedAt.formatted(date: .abbreviated, time: .shortened))
            }
            if let checksum = request?.checksum, !checksum.isEmpty {
                field(t("inspector.checksum"), checksum)
            }
            field(t("library.category"), OrganizationStore.shared.rules.category(of: download).label)
        }
    }

    private func field(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Text(verbatim: value)
                .font(.caption)
                .textSelection(.enabled)
                .lineLimit(4)
                .truncationMode(.middle)
        }
    }

    private var statusText: String {
        switch download.status {
        case .queued: t("queue.waiting")
        case .downloading, .finishing: snapshot?.progress.map { "\($0.percent) · \($0.speed)" } ?? t("library.status.downloading")
        case .paused: t("queue.paused")
        case .completed: t("library.status.completed")
        case .error: download.errorMessage ?? t("library.status.error")
        case .canceled: t("library.status.canceled")
        }
    }

    private var sizeText: String? {
        if let snapshot, let written = snapshot.downloadedBytes {
            let done = DownloadProgress.formatBytes(Double(written))
            guard let total = snapshot.totalBytes else { return done }
            return "\(done) / \(DownloadProgress.formatBytes(Double(total)))"
        }
        guard let path = download.outputPath,
              let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64,
              download.status == .completed
        else { return nil }
        return DownloadProgress.formatBytes(Double(size))
    }

    // MARK: - Connections

    @ViewBuilder
    private var connections: some View {
        if let snapshot, !snapshot.connectionDetails.isEmpty {
            ForEach(snapshot.connectionDetails, id: \.segment) { connection in
                connectionRow(connection, segment: snapshot.segments.first { $0.index == connection.segment })
                Divider()
            }
        } else if let snapshot, snapshot.connections > 0 {
            Text(t("inspector.connectionsCount", ["count": "\(snapshot.connections)"]))
                .foregroundStyle(.secondary)
        } else {
            Text(isRunning ? t("inspector.noConnections") : t("inspector.notRunning"))
                .foregroundStyle(.secondary)
        }
    }

    private func connectionRow(_ connection: ConnectionDetail, segment: Segment?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(t("inspector.connection", ["number": "\(connection.segment + 1)"])).font(.callout.bold())
                Spacer()
                if connection.retrying {
                    Text(t("inspector.retrying", ["count": "\(connection.attempts)"]))
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text(DownloadProgress.formatBytes(segmentSpeeds[connection.segment] ?? 0) + "/s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let segment, segment.end != .max {
                Text(t("inspector.range", [
                    "from": DownloadProgress.formatBytes(Double(segment.start)),
                    "to": DownloadProgress.formatBytes(Double(segment.end + 1)),
                    "done": DownloadProgress.formatBytes(Double(segment.written)),
                ]))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                ProgressView(value: Double(segment.written), total: Double(max(1, segment.end - segment.start + 1)))
                    .controlSize(.small)
            }
        }
    }

    // MARK: - Log

    @ViewBuilder
    private var logList: some View {
        if log.isEmpty {
            Text(t("inspector.logEmpty")).foregroundStyle(.secondary)
        } else {
            ForEach(log.reversed()) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(entry.at.formatted(date: .omitted, time: .standard))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t("activity.\(entry.kind.rawValue)")).font(.caption)
                        if let detail = entry.detail, !detail.isEmpty {
                            Text(verbatim: detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}

/// The file as a bar, with what each segment has written filled in.
struct SegmentMap: View {
    let segments: [Segment]
    let total: Int64

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.secondary.opacity(0.2)))
            let scale = size.width / CGFloat(total)
            for segment in segments where segment.written > 0 {
                let rect = CGRect(
                    x: CGFloat(segment.start) * scale, y: 0,
                    width: max(1, CGFloat(segment.written) * scale), height: size.height
                )
                context.fill(Path(rect), with: .color(.accentColor))
            }
            // Where one segment ends and the next begins.
            for segment in segments where segment.start > 0 {
                let x = CGFloat(segment.start) * scale
                context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(.primary.opacity(0.35)))
            }
        }
        .frame(height: 14)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .accessibilityElement()
        .accessibilityLabel(t("inspector.segmentMap"))
        .accessibilityValue(t("inspector.segmentMapValue", [
            "percent": "\(Int(Double(segments.map(\.written).reduce(0, +)) / Double(total) * 100))",
            "count": "\(segments.count)",
        ]))
    }
}

/// The last minute of speed, newest on the right.
struct SpeedChart: View {
    let values: [Double]
    /// Off in tight spaces like the menu bar panel, where the line alone reads better.
    var showsAxis = true

    private var ticks: [Double] { binaryAxisTicks(upTo: values.max() ?? 0, count: 2) }

    var body: some View {
        let length = DownloadManager.historyLength
        let points = values.suffix(length).enumerated().map { (second: $0.offset - min(values.count, length) + 1, speed: $0.element) }
        Chart(points, id: \.second) { point in
            AreaMark(x: .value("s", point.second), y: .value("B/s", point.speed))
                .foregroundStyle(.linearGradient(
                    colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.05)],
                    startPoint: .top, endPoint: .bottom
                ))
            LineMark(x: .value("s", point.second), y: .value("B/s", point.speed))
                .foregroundStyle(Color.accentColor)
        }
        .chartXScale(domain: -(length - 1)...0)
        .chartXAxis(.hidden)
        .chartYScale(domain: 0...(ticks.last ?? 1))
        .chartYAxis {
            if showsAxis {
                AxisMarks(position: .leading, values: ticks) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let speed = value.as(Double.self) {
                            Text(DownloadProgress.formatBytes(speed) + "/s").font(.caption2)
                        }
                    }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(t("inspector.speed"))
        .accessibilityValue((values.last).map { DownloadProgress.formatBytes($0) + "/s" } ?? "")
    }
}

/// Round axis values for byte amounts, in steps of 1, 2 or 5 of a binary
/// unit (KiB, MiB…), so labels read "50 MiB" instead of "47.68 MiB".
/// Starts at 0 and ends at or above `maximum`.
func binaryAxisTicks(upTo maximum: Double, count: Int) -> [Double] {
    guard maximum > 0, count > 0 else { return [0, 1024] }
    var unit = 1.0
    while maximum / unit >= 1024 { unit *= 1024 }
    let rough = maximum / unit / Double(count)
    var magnitude = 1.0
    while magnitude * 10 <= rough { magnitude *= 10 }
    let step = ([1.0, 2, 5, 10].first { $0 * magnitude >= rough } ?? 10) * magnitude * unit
    let steps = Int((maximum / step).rounded(.up))
    return (0...max(steps, 1)).map { Double($0) * step }
}
