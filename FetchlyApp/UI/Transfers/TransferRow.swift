import AppKit
import FetchlyCore
import SwiftUI

/// What the page does with a row beyond the download itself.
struct TransferRowActions {
    /// Opens the file in Quick Look.
    var quickLook: (URL) -> Void
    /// Asks before the row goes.
    var askDelete: () -> Void
}

/// A download that started: what it is, how fast and how long still, and its
/// file as a grid of blocks. The figures change four times a second, so they
/// are views of their own: the card around them, with its menu, stays.
struct TransferCard: View {
    let download: Download
    let isSelected: Bool
    let actions: TransferRowActions

    private var viewModel: TransfersViewModel { .shared }
    private var id: Int64 { download.id ?? -1 }
    private var isPaused: Bool { download.status == .paused }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                IconTile(systemImage: OrganizationStore.shared.rules.category(of: download).systemImage, lit: !isPaused)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: download.shownTitle)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(Theme.text)
                    TransferDetails(download: download)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                TransferSpeed(download: download)
                buttons
            }
            TransferGrid(download: download)
        }
        .padding(EdgeInsets(top: 14, leading: 16, bottom: 15, trailing: 14))
        .card(selected: isSelected)
        .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .contextMenu { TransferMenu(download: download, actions: actions) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(download.shownTitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            if isPaused {
                IconButton(t("queue.startNow"), "bolt") { Task { await viewModel.startNow(id) } }
            }
            // Nothing to pause in a finishing download: it only merges what
            // it already has.
            if download.status != .finishing {
                IconButton(isPaused ? t("queue.resume") : t("queue.pause"), isPaused ? "play.fill" : "pause.fill") {
                    Task { await TransfersViewModel.togglePause(download) }
                }
            }
            IconButton(t("queue.cancel"), "xmark") { Task { await viewModel.cancel(id) } }
        }
    }
}

/// What is known now of a download that started, for the card's figures.
@MainActor
struct LiveTransfer {
    let download: Download
    private let id: Int64
    let isPaused: Bool

    init(_ download: Download) {
        self.download = download
        id = download.id ?? -1
        isPaused = download.status == .paused
    }

    private var viewModel: TransfersViewModel { .shared }
    var snapshot: TransferSnapshot? { isPaused ? viewModel.pausedSnapshots[id] : viewModel.snapshots[id] }
    var progress: DownloadProgress? {
        download.status == .downloading ? snapshot?.progress ?? DownloadEventCenter.shared.progressById[id] : nil
    }

    /// The line under the name: how much is in, connections or peers.
    var facts: [String] {
        if download.status == .finishing { return [t("queue.finishing")] }
        if isPaused { return [t("queue.paused")] + [amount].compactMap { $0 } }
        let torrent = viewModel.torrents[id]
        if let torrent, torrent.state == .checking || torrent.state == .metadata {
            return [t(torrent.state == .checking ? "queue.torrentChecking" : "queue.torrentMetadata")]
        }
        var facts = [amount ?? progress?.percent.trimmingCharacters(in: .whitespaces) ?? "0%"]
        if let torrent {
            facts.append(t("queue.peers", ["peers": "\(torrent.peers)", "seeds": "\(torrent.seeds)"]))
            if torrent.uploadRate > 0 {
                facts.append(t("queue.uploadSpeed", ["speed": Figures.speed(Double(torrent.uploadRate))]))
            }
        } else if let connections = snapshot?.connections, connections > 1 {
            facts.append(t("queue.connections", ["count": "\(connections)"]))
        } else if snapshot?.connections == 0, snapshot?.downloadedBytes != nil {
            // Every connection to this server is taken by other downloads.
            facts.append(t("queue.waitingForServer"))
        }
        if download.kind == .media, download.formatSelector.contains("+") { facts.append(t("queue.mergedAtEnd")) }
        return facts
    }

    /// "412 MB of 1.09 GB"; nil while no bytes are known.
    private var amount: String? {
        guard let written = snapshot?.downloadedBytes else { return nil }
        guard let total = snapshot?.totalBytes, total > 0 else { return Figures.size(written) }
        return t("queue.bytesOf", ["done": Figures.size(min(written, total)), "total": Figures.size(total)])
    }

    /// How much is in, from 0 to 1; nil while the size is not known.
    var fraction: Double? {
        if let snapshot, let total = snapshot.totalBytes, total > 0 {
            return min(1, Double(snapshot.downloadedBytes ?? 0) / Double(total))
        }
        return snapshot?.downloadedBytes != nil ? nil : (progress?.percentValue ?? 0) / 100
    }

    /// What the grid can show of this download, the most detailed first.
    var fill: BlockGrid.Fill {
        if download.status == .finishing { return .unknown(complete: true) }
        if let pieces = viewModel.pieces[id], !pieces.isEmpty {
            return .pieces(pieces, before: isPaused ? [] : viewModel.earlierPieces[id] ?? [])
        }
        if let snapshot, let total = snapshot.totalBytes, total > 0, !snapshot.segments.isEmpty {
            return .segments(snapshot.segments, total: total, active: snapshot.writingSegments)
        }
        guard let fraction else {
            // Bytes without a size: the server didn't say how big.
            return isPaused ? .fraction(0, live: false) : .unknown(complete: false)
        }
        return .fraction(fraction, live: progress?.bytesPerSecond ?? 0 > 0)
    }

    var spoken: String {
        var parts = [fraction.map { "\(Int($0 * 100))%" }].compactMap { $0 } + facts
        if let speed = progress?.bytesPerSecond { parts.append(Figures.speed(speed)) }
        if let seconds = progress?.secondsLeft { parts.append(t("queue.eta", ["eta": TimeText.short(seconds)])) }
        return parts.joined(separator: ", ")
    }
}

/// The line under the name, with a warning for a file that would start over
/// after a pause.
private struct TransferDetails: View {
    let download: Download

    var body: some View {
        let live = LiveTransfer(download)
        HStack(spacing: 10) {
            Text(verbatim: live.facts.joined(separator: " · "))
            if !live.isPaused, live.snapshot?.canResume == false {
                Label(t("queue.cantResume"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.warning)
                    .help(t("queue.cantResume"))
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Theme.tertiary)
        .monospacedDigit()
    }
}

private struct TransferSpeed: View {
    let download: Download

    var body: some View {
        let progress = LiveTransfer(download).progress
        VStack(alignment: .trailing, spacing: 1) {
            if let speed = progress?.bytesPerSecond {
                Text(verbatim: Figures.speed(speed)).font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.text)
            }
            if let seconds = progress?.secondsLeft {
                Text(verbatim: TimeText.short(seconds)).font(.system(size: 12)).foregroundStyle(Theme.tertiary)
            }
        }
        .monospacedDigit()
        .fixedSize()
    }
}

/// The file. VoiceOver reads it as a progress bar, with the row's name and
/// everything the lines above it show.
struct TransferGrid: View {
    let download: Download
    /// One row of smaller blocks, as in the menu bar panel.
    var isSmall = false

    var body: some View {
        let live = LiveTransfer(download)
        BlockGrid(fill: live.fill, rows: isSmall ? 1 : 2, blockSize: isSmall ? CGSize(width: 6.5, height: 8) : BlockGrid.blockSize)
            .accessibilityRepresentation {
                Group {
                    if let fraction = live.fraction { ProgressView(value: fraction) } else { ProgressView() }
                }
                .accessibilityLabel(download.shownTitle)
                .accessibilityValue(live.spoken)
            }
    }
}

/// A download on one line, in a card with others like it: waiting, seeding,
/// failed or canceled.
struct TransferLine: View {
    let download: Download
    /// What the queue starts before this one; nil for the first, and for a
    /// row that doesn't wait.
    var startsAfter: Download?
    let isSelected: Bool
    let actions: TransferRowActions
    static let height: CGFloat = 38

    private var viewModel: TransfersViewModel { .shared }
    private var id: Int64 { download.id ?? -1 }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(download.status == .error ? Theme.bad : Theme.tertiary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(verbatim: download.shownTitle)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Theme.text)
                .layoutPriority(1)
            if download.status == .queued {
                // Whole or not at all: next to the inspector there may be room
                // for one letter of it.
                ViewThatFits(in: .horizontal) {
                    detailText
                    Color.clear.frame(width: 0, height: 0)
                }
            } else {
                detailText
            }
            Spacer(minLength: 0)
            buttons
        }
        .lineLimit(1)
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .frame(height: Self.height)
        .background(isSelected ? Theme.accentSoft : .clear)
        .contentShape(Rectangle())
        .contextMenu { TransferMenu(download: download, actions: actions) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(download.shownTitle + ", " + detail)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var detailText: some View {
        Text(verbatim: detail)
            .font(.system(size: 12.5))
            .foregroundStyle(download.status == .error ? Theme.bad : Theme.tertiary)
            .monospacedDigit()
            .help(detail)
    }

    private var symbol: String {
        switch download.status {
        case .queued: "clock"
        case .error: "exclamationmark.triangle"
        case .canceled: "xmark.circle"
        default: "arrow.up"
        }
    }

    private var detail: String {
        switch download.status {
        case .queued:
            return startsAfter.map { t("queue.after", ["title": $0.shownTitle]) } ?? t("queue.first")
        case .error:
            let message = download.errorMessage ?? t("library.status.error")
            // Core writes a language-neutral marker for the "interrupted by a
            // crash/quit" case; everything else is the engine's own text.
            return message == DownloadRepository.interruptedErrorMessage ? t("library.status.interruptedHint") : failureText(message)
        case .canceled:
            return t("library.status.canceled") + " · " + download.endedText
        default:
            guard let torrent = viewModel.torrents[id] else { return t("queue.seeding") }
            return [
                t("queue.uploadSpeed", ["speed": Figures.speed(Double(torrent.uploadRate))]),
                t("queue.ratio", ["ratio": torrent.ratioText]),
                t("queue.peers", ["peers": "\(torrent.peers)", "seeds": "\(torrent.seeds)"]),
            ].joined(separator: " · ")
        }
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            switch download.status {
            case .queued:
                IconButton(t("queue.startNow"), "bolt") { Task { await viewModel.startNow(id) } }
                IconButton(t("queue.pause"), "pause") { Task { await TransfersViewModel.togglePause(download) } }
                IconButton(t("queue.cancel"), "xmark") { Task { await viewModel.cancel(id) } }
            case .error, .canceled:
                // Everything a retry needs (url, format, folder) is already on
                // the row, so it doesn't have to be set up again by hand.
                IconButton(t("library.retry"), "arrow.clockwise") { viewModel.retry(download) }
                IconButton(t("library.delete"), "trash", action: actions.askDelete)
            default:
                IconButton(t("queue.stopSeeding"), "stop.fill") { Task { await viewModel.stopSeeding(id) } }
                if let url = download.finishedFile {
                    IconButton(t("library.reveal"), "folder") { viewModel.reveal(url.path) }
                }
                IconButton(t("library.delete"), "trash", action: actions.askDelete)
            }
        }
    }
}

/// What can be done with a download, in every place that shows one.
struct TransferMenu: View {
    let download: Download
    let actions: TransferRowActions

    private var viewModel: TransfersViewModel { .shared }
    private var id: Int64 { download.id ?? -1 }

    var body: some View {
        if download.status == .queued || download.status == .paused {
            Button(t("queue.startNow")) { Task { await viewModel.startNow(id) } }
        }
        if download.status == .paused {
            Button(t("queue.resume")) { Task { await TransfersViewModel.togglePause(download) } }
        } else if download.status == .downloading || download.status == .queued {
            Button(t("queue.pause")) { Task { await TransfersViewModel.togglePause(download) } }
        }
        if let url = download.finishedFile {
            Button(t("transfers.open")) { viewModel.open(url.path) }
            Button(t("library.quickLook")) { actions.quickLook(url) }
            Button(t("library.reveal")) { viewModel.reveal(url.path) }
        }
        if viewModel.isSeeding(download) {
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
            Button(t("transfers.deleteMenu"), role: .destructive, action: actions.askDelete)
        }
    }
}

/// "Category" in a row's context menu: the automatic choice or one of them.
struct CategoryMenu: View {
    let record: Download
    let choose: (FileCategory?) -> Void

    var body: some View {
        Menu(t("library.category")) {
            let automatic = OrganizationStore.shared.rules.category(of: { var row = record; row.category = nil; return row }())
            Button {
                choose(nil)
            } label: {
                checked(record.category == nil, t("library.categoryAutomatic", ["category": automatic.label]))
            }
            Divider()
            ForEach(FileCategory.allCases, id: \.self) { category in
                Button {
                    choose(category)
                } label: {
                    checked(record.category == category, category.label)
                }
            }
        }
    }

    @ViewBuilder
    private func checked(_ on: Bool, _ title: String) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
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

extension TransferSnapshot {
    /// The segments a connection is writing now, not those waiting to try again.
    var writingSegments: Set<Int> {
        // FTP has one connection and one segment, and no details about it.
        if connectionDetails.isEmpty { return connections > 0 ? Set(segments.map(\.index)) : [] }
        return Set(connectionDetails.filter { !$0.retrying }.map(\.segment))
    }
}

extension Download {
    var shownTitle: String { title.isEmpty ? url : title }

    /// The finished file, when it is still where it was saved.
    var finishedFile: URL? {
        guard status == .completed, let outputPath, FileManager.default.fileExists(atPath: outputPath) else { return nil }
        return URL(fileURLWithPath: outputPath)
    }

    /// When it ended: the time today, the date before that.
    @MainActor var endedText: String {
        let date = completedAt ?? createdAt
        return Calendar.current.isDateInToday(date)
            ? date.shown(date: .omitted, time: .shortened)
            : date.shown(date: .abbreviated, time: .omitted)
    }
}
