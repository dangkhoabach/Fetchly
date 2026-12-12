import AppKit
import FetchlyCore
import SwiftUI

/// One download in the transfer list, in any state: what it is and its
/// buttons on top, then how far it got, or how it ended, under them.
struct TransferRow: View {
    let download: Download
    /// Opens the file in Quick Look.
    let quickLook: (URL) -> Void
    /// Asks before the row goes.
    let askDelete: () -> Void

    private var viewModel: TransfersViewModel { .shared }
    private var eventCenter: DownloadEventCenter { DownloadEventCenter.shared }
    private var id: Int64 { download.id ?? -1 }
    private var snapshot: TransferSnapshot? { viewModel.snapshots[id] }
    private var progress: DownloadProgress? { snapshot?.progress ?? eventCenter.progressById[id] }
    private var torrent: TorrentStatus? { viewModel.torrents[id] }
    private var isSeeding: Bool { viewModel.isSeeding(download) }
    private var title: String { download.title.isEmpty ? download.url : download.title }

    private var fileURL: URL? { download.finishedFile }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            icon
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    Text(verbatim: title).font(.body.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    buttons
                }
                status
            }
        }
        .padding(.vertical, 6)
        .contextMenu { menuItems }
    }

    private var icon: some View {
        let symbol = isSeeding ? "arrow.up" : OrganizationStore.shared.rules.category(of: download).systemImage
        let lit = isSeeding || download.status == .downloading || download.status == .finishing
        return Image(systemName: symbol)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(lit ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .frame(width: 30, height: 30)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
    }

    // MARK: The line under the name

    @ViewBuilder
    private var status: some View {
        switch download.status {
        case .queued:
            // A determinate 0% bar would read as "started but stuck".
            caption(t("queue.waiting"))
        case .paused:
            // The download continues from its data on Resume.
            caption(t("queue.paused"))
        case .finishing:
            SegmentBar(fill: .unknown)
            caption(t("queue.finishing"))
        case .downloading:
            progressBar
            details
        case .completed:
            if isSeeding {
                seedingDetails
            } else {
                caption(ended)
            }
        case .error:
            let message = download.errorMessage ?? t("library.status.error")
            // Core writes a language-neutral marker for the "interrupted by a
            // crash/quit" case; everything else is the engine's own text.
            let shown = message == DownloadRepository.interruptedErrorMessage ? t("library.status.interruptedHint") : message
            Text(verbatim: shown).font(.caption).foregroundStyle(.red).lineLimit(1).help(shown)
        case .canceled:
            caption(t("library.status.canceled") + " · " + ended)
        }
    }

    /// When it ended and what kind of file it is.
    private var ended: String {
        let date = (download.completedAt ?? download.createdAt).formatted(date: .abbreviated, time: .shortened)
        return [date, OrganizationStore.shared.rules.category(of: download).label].joined(separator: " · ")
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }

    private var progressBar: some View {
        SegmentBar(fill: barFill)
            // VoiceOver reads the bar as a progress bar, with the row's name
            // and everything the line under it shows.
            .accessibilityRepresentation {
                Group {
                    if let fraction = barFraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()
                    }
                }
                .accessibilityLabel(title)
                .accessibilityValue(spokenProgress)
            }
    }

    /// How much is in, from 0 to 1; nil while the size is not known.
    private var barFraction: Double? {
        if let snapshot, let total = snapshot.totalBytes, total > 0 {
            return min(1, Double(snapshot.downloadedBytes ?? 0) / Double(total))
        }
        return snapshot?.downloadedBytes != nil ? nil : percent / 100
    }

    /// What the bar can show of this download, the most detailed first.
    private var barFill: SegmentBar.Fill {
        if let pieces = viewModel.pieces[id], !pieces.isEmpty {
            return .pieces(pieces)
        }
        if let snapshot, let total = snapshot.totalBytes, total > 0 {
            return snapshot.segments.isEmpty
                ? .fraction(Double(snapshot.downloadedBytes ?? 0) / Double(total))
                : .segments(snapshot.segments, total: total)
        }
        if snapshot?.downloadedBytes != nil {
            // Bytes without a size: the server didn't say how big.
            return .unknown
        }
        return .fraction(percent / 100)
    }

    private var percent: Double { progress?.percentValue ?? 0 }

    /// In the same units as the speed beside it.
    private static func bytes(_ count: Int64) -> String {
        DownloadProgress.formatBytes(Double(count))
    }

    private var spokenProgress: String {
        var parts: [String] = []
        if let written = snapshot?.downloadedBytes, let total = snapshot?.totalBytes, total > 0 {
            parts.append("\(Int(Double(min(written, total)) / Double(total) * 100))%")
            parts.append(t("queue.bytesOf", ["done": Self.bytes(written), "total": Self.bytes(total)]))
        } else if let written = snapshot?.downloadedBytes {
            parts.append(Self.bytes(written))
        } else {
            parts.append("\(Int(percent))%")
        }
        if let speed = progress?.speed.trimmingCharacters(in: .whitespaces), !speed.isEmpty { parts.append(speed) }
        if let eta = progress?.eta.trimmingCharacters(in: .whitespaces), !eta.isEmpty {
            parts.append(t("queue.eta", ["eta": eta]))
        }
        return parts.joined(separator: ", ")
    }

    /// Bytes or percent, speed, connections, a warning for a file that would
    /// start over after a pause, and time left. A torrent shows its peers and
    /// upload speed instead of connections.
    private var details: some View {
        HStack(spacing: 12) {
            if let torrent, torrent.state == .checking || torrent.state == .metadata {
                Text(t(torrent.state == .checking ? "queue.torrentChecking" : "queue.torrentMetadata"))
            } else if let written = snapshot?.downloadedBytes {
                if let total = snapshot?.totalBytes, total > 0 {
                    Text(t("queue.bytesOf", ["done": Self.bytes(written), "total": Self.bytes(total)]))
                } else {
                    Text(Self.bytes(written))
                }
            } else {
                Text(progress?.percent.trimmingCharacters(in: .whitespaces) ?? "0%")
            }
            if let speed = progress?.speed.trimmingCharacters(in: .whitespaces), !speed.isEmpty {
                Text(speed)
            }
            if let torrent {
                if torrent.uploadRate > 0 {
                    Text(t("queue.uploadSpeed", ["speed": DownloadProgress.formatBytes(Double(torrent.uploadRate)) + "/s"]))
                }
                Text(t("queue.peers", ["peers": "\(torrent.peers)", "seeds": "\(torrent.seeds)"]))
            } else if let connections = snapshot?.connections, connections > 1 {
                Text(t("queue.connections", ["count": "\(connections)"]))
            } else if snapshot?.connections == 0, snapshot?.downloadedBytes != nil {
                // Every connection to this server is taken by other downloads.
                Text(t("queue.waitingForServer"))
            }
            // On this line, not under it: the list doesn't grow a row that
            // is already shown, and this is known only once the server answers.
            if snapshot?.canResume == false {
                Label(t("queue.cantResume"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(t("queue.cantResume"))
            }
            Spacer()
            if let eta = progress?.eta.trimmingCharacters(in: .whitespaces), !eta.isEmpty {
                Text(t("queue.eta", ["eta": eta]))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        // One line at any width: the list doesn't grow a row it shows.
        .lineLimit(1)
    }

    /// A finished torrent still sharing: how much it sent.
    private var seedingDetails: some View {
        HStack(spacing: 12) {
            if let torrent {
                Text(t("queue.uploadSpeed", ["speed": DownloadProgress.formatBytes(Double(torrent.uploadRate)) + "/s"]))
                Text(t("queue.ratio", ["ratio": torrent.ratioText]))
                Text(t("queue.peers", ["peers": "\(torrent.peers)", "seeds": "\(torrent.seeds)"]))
            } else {
                Text(t("queue.seeding"))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        // One line at any width: the list doesn't grow a row it shows.
        .lineLimit(1)
    }

    // MARK: Buttons and menu

    private var buttons: some View {
        HStack(spacing: 12) {
            switch download.status {
            case .queued, .paused, .downloading, .finishing:
                if download.status == .queued || download.status == .paused {
                    button(t("queue.startNow"), "bolt.fill") { Task { await viewModel.startNow(id) } }
                }
                // Nothing to pause in a finishing download: it only merges
                // what it already has.
                if download.status != .finishing {
                    let isPaused = download.status == .paused
                    button(isPaused ? t("queue.resume") : t("queue.pause"), isPaused ? "play.fill" : "pause.fill") {
                        Task { await TransfersViewModel.togglePause(download) }
                    }
                }
                button(t("queue.cancel"), "xmark") { Task { await viewModel.cancel(id) } }
            case .completed:
                if isSeeding {
                    button(t("queue.stopSeeding"), "stop.fill") { Task { await viewModel.stopSeeding(id) } }
                }
                if let url = fileURL {
                    button(t("transfers.open"), "arrow.up.forward.square") { viewModel.open(url.path) }
                    button(t("library.reveal"), "folder") { viewModel.reveal(url.path) }
                }
                button(t("library.delete"), "trash", action: askDelete)
            case .error, .canceled:
                // Everything a retry needs (url, format, folder) is already on
                // the row, so it doesn't have to be set up again by hand.
                button(t("library.retry"), "arrow.clockwise") { viewModel.retry(download) }
                button(t("library.delete"), "trash", action: askDelete)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }

    private func button(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .help(label)
            .accessibilityLabel(label)
    }

    @ViewBuilder
    private var menuItems: some View {
        if download.status == .queued || download.status == .paused {
            Button(t("queue.startNow")) { Task { await viewModel.startNow(id) } }
        }
        if download.status == .paused {
            Button(t("queue.resume")) { Task { await TransfersViewModel.togglePause(download) } }
        } else if download.status == .downloading || download.status == .queued {
            Button(t("queue.pause")) { Task { await TransfersViewModel.togglePause(download) } }
        }
        if let url = fileURL {
            Button(t("transfers.open")) { viewModel.open(url.path) }
            Button(t("library.quickLook")) { quickLook(url) }
            Button(t("library.reveal")) { viewModel.reveal(url.path) }
        }
        if isSeeding {
            Button(t("queue.stopSeeding")) { Task { await viewModel.stopSeeding(id) } }
        }
        if download.status == .error || download.status == .canceled {
            Button(t("library.retry")) { viewModel.retry(download) }
        }
        Button(t("queue.copyLink")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(download.url, forType: .string)
        }
        // For a download still running, decides what happens when it
        // finishes; the folder was chosen at the start.
        CategoryMenu(record: download) { viewModel.setCategory(id, $0) }
        Divider()
        TorrentMenuItems(download: download)
        if download.status.isActive {
            Button(t("queue.cancel"), role: .destructive) { Task { await viewModel.cancel(id) } }
        } else {
            Button(t("transfers.deleteMenu"), role: .destructive, action: askDelete)
        }
    }
}

extension DownloadProgress {
    /// The percent the engine wrote as text, as a number; 0 when it can't be read.
    var percentValue: Double {
        let cleaned = percent
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: ",", with: ".")
        return Double(cleaned) ?? 0
    }
}

extension Download {
    /// The row's identity in the list: its id and whether it shows a bar.
    /// In a split view the list measures a row it adds once and keeps that
    /// height, so a row that gains or loses the bar is a new row there.
    var listKey: String {
        "\(id ?? -1)-\(status == .downloading || status == .finishing ? "bar" : "line")"
    }

    /// The finished file, when it is still where it was saved.
    var finishedFile: URL? {
        guard status == .completed, let outputPath, FileManager.default.fileExists(atPath: outputPath) else { return nil }
        return URL(fileURLWithPath: outputPath)
    }
}
