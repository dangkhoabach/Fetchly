import AppKit
import FetchlyCore
import SwiftUI

struct QueueView: View {
    @State private var viewModel = QueueViewModel()
    @Bindable private var navigation = AppNavigationState.shared
    private var eventCenter: DownloadEventCenter { DownloadEventCenter.shared }
    private var policy: QueuePolicyController { QueuePolicyController.shared }
    @State private var selection: Int64?
    @State private var showInspector = false

    var body: some View {
        VStack(spacing: 0) {
            if let summary = policy.summary {
                holdBanner(summary)
                Divider()
            }
            list
        }
        // What ⌘. acts on, only while the queue is on screen: every tab
        // stays mounted.
        .focusedSceneValue(
            \.selectedDownload,
            navigation.selectedSection == .queue ? viewModel.downloads.first { $0.id == selection } : nil
        )
        .sheet(isPresented: $navigation.showCreateTorrent) { CreateTorrentView() }
        .inspector(isPresented: $showInspector) {
            DownloadInspector(download: DownloadListStore.shared.all.first { $0.id == selection })
        }
        .toolbar {
            // Same guard as Home's toolbar: every tab stays mounted.
            if navigation.selectedSection == .queue {
                ToolbarItemGroup(placement: .automatic) {
                    Button {
                        Task { await viewModel.pauseAll() }
                    } label: {
                        Label(t("queue.pauseAll"), systemImage: "pause.circle")
                    }
                    .help(t("queue.pauseAll"))
                    .disabled(!viewModel.downloads.contains { $0.status == .downloading || $0.status == .queued })
                    Button {
                        Task { await viewModel.resumeAll() }
                    } label: {
                        Label(t("queue.resumeAll"), systemImage: "play.circle")
                    }
                    .help(t("queue.resumeAll"))
                    .disabled(!viewModel.downloads.contains { $0.status == .paused })
                    Button {
                        navigation.showCreateTorrent = true
                    } label: {
                        Label(t("menu.createTorrent"), systemImage: "doc.badge.plus")
                    }
                    .help(t("menu.createTorrent"))
                    Button {
                        showInspector.toggle()
                    } label: {
                        Label(t("inspector.toggle"), systemImage: "sidebar.trailing")
                    }
                    .help(t("inspector.toggle"))
                }
            }
        }
        .task { viewModel.start() }
        .task(id: navigation.selectedSection == .queue) {
            guard navigation.selectedSection == .queue else { return }
            await viewModel.followSnapshots()
        }
    }

    /// What holds or slows the queue, so a waiting row doesn't look stuck.
    private func holdBanner(_ summary: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: policy.holds.isEmpty ? "tortoise" : "pause.circle")
                .foregroundStyle(.orange)
            Text(summary).font(.callout)
            Spacer()
            if policy.holds.isEmpty, policy.slowManual {
                Button(t("hold.slowOff")) { policy.setSlowManual(false) }
            }
            Button(t("hold.openSettings")) { navigation.selectedSection = .settings }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.1))
    }

    @ViewBuilder
    private var list: some View {
        if viewModel.downloads.isEmpty && viewModel.seeding.isEmpty {
            Text(t("queue.empty"))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // A real `List` (not a hand-rolled `ScrollView`/`VStack`) so
            // rows get the system's native background/hover/separator
            // chrome — and, on macOS 26+, the Liquid Glass sidebar/list
            // material automatically, with no styling of our own.
            List(selection: $selection) {
                if !viewModel.started.isEmpty {
                    Section(t("queue.section.started")) {
                        ForEach(viewModel.started) { row($0).tag($0.id ?? -1) }
                    }
                }
                if !viewModel.waiting.isEmpty {
                    // Only the waiting ones can be reordered: the order is
                    // which starts next.
                    Section(t("queue.section.waiting")) {
                        ForEach(viewModel.waiting) { row($0).tag($0.id ?? -1) }
                            .onMove { viewModel.moveWaiting(from: $0, to: $1) }
                    }
                }
                if !viewModel.seeding.isEmpty {
                    // Finished, out of the queue, and still sharing.
                    Section(t("queue.section.seeding")) {
                        ForEach(viewModel.seeding) { seedingRow($0).tag($0.id ?? -1) }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private func percent(from progress: DownloadProgress?) -> Double {
        guard let progress else { return 0 }
        let cleaned = progress.percent
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: ",", with: ".")
        return Double(cleaned) ?? 0
    }

    /// In the same units as the speed beside it.
    private static func bytes(_ count: Int64) -> String {
        DownloadProgress.formatBytes(Double(count))
    }

    @ViewBuilder
    private func row(_ download: Download) -> some View {
        let id = download.id ?? -1
        let snapshot = viewModel.snapshots[id]
        let progress = snapshot?.progress ?? eventCenter.progressById[id]

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: download.kindSymbol)
                    .foregroundStyle(.secondary)
                Text(download.title.isEmpty ? download.url : download.title).font(.callout).lineLimit(1)
                Spacer()
                buttons(download)
            }

            switch download.status {
            case .queued:
                // A determinate 0% bar would read as "started but stuck".
                Text(t("queue.waiting")).font(.caption).foregroundStyle(.secondary)
            case .paused:
                // The download continues from its data on Resume.
                Text(t("queue.paused")).font(.caption).foregroundStyle(.secondary)
            case .finishing:
                ProgressView().progressViewStyle(.linear)
                Text(t("queue.finishing")).font(.caption).foregroundStyle(.secondary)
            default:
                Group {
                    if let written = snapshot?.downloadedBytes, let total = snapshot?.totalBytes, total > 0 {
                        ProgressView(value: Double(min(written, total)), total: Double(total))
                    } else if snapshot?.downloadedBytes != nil {
                        // Bytes without a size: the server didn't say how big.
                        ProgressView().progressViewStyle(.linear)
                    } else {
                        ProgressView(value: percent(from: progress), total: 100)
                    }
                }
                // VoiceOver reads the bar as the row's name and everything
                // the line under it shows.
                .accessibilityLabel(download.title.isEmpty ? download.url : download.title)
                .accessibilityValue(spokenProgress(snapshot: snapshot, progress: progress))
                details(snapshot: snapshot, progress: progress, torrent: viewModel.torrents[id])
            }
        }
        .padding(.vertical, 6)
        .contextMenu { menuItems(download) }
    }

    private func spokenProgress(snapshot: TransferSnapshot?, progress: DownloadProgress?) -> String {
        var parts: [String] = []
        if let written = snapshot?.downloadedBytes, let total = snapshot?.totalBytes, total > 0 {
            parts.append("\(Int(Double(min(written, total)) / Double(total) * 100))%")
            parts.append(t("queue.bytesOf", ["done": Self.bytes(written), "total": Self.bytes(total)]))
        } else if let written = snapshot?.downloadedBytes {
            parts.append(Self.bytes(written))
        } else {
            parts.append("\(Int(percent(from: progress)))%")
        }
        if let speed = progress?.speed.trimmingCharacters(in: .whitespaces), !speed.isEmpty { parts.append(speed) }
        if let eta = progress?.eta.trimmingCharacters(in: .whitespaces), !eta.isEmpty {
            parts.append(t("queue.eta", ["eta": eta]))
        }
        return parts.joined(separator: ", ")
    }

    /// Bytes or percent, speed, connections and time left, then a warning
    /// for a file that would start over after a pause. A torrent shows its
    /// peers and upload speed instead of connections.
    @ViewBuilder
    private func details(snapshot: TransferSnapshot?, progress: DownloadProgress?, torrent: TorrentStatus?) -> some View {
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
            Spacer()
            if let eta = progress?.eta.trimmingCharacters(in: .whitespaces), !eta.isEmpty {
                Text(t("queue.eta", ["eta": eta]))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        if snapshot?.canResume == false {
            Label(t("queue.cantResume"), systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    /// A finished torrent still sharing: how much it sent, and Stop.
    private func seedingRow(_ download: Download) -> some View {
        let id = download.id ?? -1
        let status = viewModel.torrents[id]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.circle")
                    .foregroundStyle(.green)
                Text(download.title.isEmpty ? download.url : download.title).font(.callout).lineLimit(1)
                Spacer()
                Button {
                    Task { await viewModel.stopSeeding(id) }
                } label: {
                    Image(systemName: "stop.fill")
                }
                .buttonStyle(.plain)
                .help(t("queue.stopSeeding"))
                .accessibilityLabel(t("queue.stopSeeding"))
            }
            HStack(spacing: 12) {
                if let status {
                    Text(t("queue.uploadSpeed", ["speed": DownloadProgress.formatBytes(Double(status.uploadRate)) + "/s"]))
                    Text(t("queue.ratio", ["ratio": status.ratioText]))
                    Text(t("queue.peers", ["peers": "\(status.peers)", "seeds": "\(status.seeds)"]))
                } else {
                    Text(t("queue.seeding"))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .padding(.vertical, 6)
        .contextMenu {
            Button(t("queue.stopSeeding")) { Task { await viewModel.stopSeeding(id) } }
            if let path = download.outputPath {
                Button(t("library.reveal")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            }
            Button(t("torrent.recheck")) { TorrentActions.recheck(download) }
            Button(t("torrent.move")) { TorrentActions.chooseFolderAndMove(download) }
            Button(t("queue.copyLink")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(download.url, forType: .string)
            }
        }
    }

    @ViewBuilder
    private func buttons(_ download: Download) -> some View {
        let id = download.id ?? -1
        HStack(spacing: 12) {
            if download.status == .queued || download.status == .paused {
                Button {
                    Task { await viewModel.startNow(id) }
                } label: {
                    Image(systemName: "bolt.fill")
                }
                .help(t("queue.startNow"))
                .accessibilityLabel(t("queue.startNow"))
            }
            // Nothing to pause until it has actually started; a finishing
            // download only merges what it already has.
            if download.status == .downloading || download.status == .paused || download.status == .queued {
                let isPaused = download.status == .paused
                Button {
                    Task { await QueueViewModel.togglePause(download) }
                } label: {
                    Image(systemName: isPaused ? "play.fill" : "pause.fill")
                }
                .help(isPaused ? t("queue.resume") : t("queue.pause"))
                .accessibilityLabel(isPaused ? t("queue.resume") : t("queue.pause"))
            }
            Button {
                Task { await viewModel.cancel(id) }
            } label: {
                Image(systemName: "xmark")
            }
            .help(t("queue.cancel"))
            .accessibilityLabel(t("queue.cancel"))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func menuItems(_ download: Download) -> some View {
        let id = download.id ?? -1
        if download.status == .queued || download.status == .paused {
            Button(t("queue.startNow")) { Task { await viewModel.startNow(id) } }
        }
        if download.status == .paused {
            Button(t("queue.resume")) { Task { await QueueViewModel.togglePause(download) } }
        } else if download.status == .downloading || download.status == .queued {
            Button(t("queue.pause")) { Task { await QueueViewModel.togglePause(download) } }
        }
        Button(t("queue.copyLink")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(download.url, forType: .string)
        }
        // Decides what happens when it finishes; the folder was chosen at the start.
        CategoryMenu(record: download) { try? AppServices.downloadRepo.setCategory(id: id, $0) }
        Divider()
        TorrentMenuItems(download: download)
        Button(t("queue.cancel"), role: .destructive) { Task { await viewModel.cancel(id) } }
    }
}
