import AppKit
import FetchlyCore
import SwiftUI

/// The menu bar panel, laid out as in the author's other menu bar apps: a
/// header with how many are downloading, the downloads in progress, and a
/// footer with the app-level actions.
///
/// Text goes through `t()` rather than string literals: SwiftUI would
/// localize a literal against the *system* language, ignoring the language
/// picker in Settings that every other surface follows.
struct MenuBarPanelView: View {
    static let width: CGFloat = 360
    /// Past this many, the rest are counted, not listed.
    static let listedLimit = 6

    var body: some View {
        MenuBarPanelContent()
            .frame(width: Self.width)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                StatusBarController.shared.fitPanel(height: height)
            }
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct MenuBarPanelContent: View {
    private let stats = MenuBarStatsViewModel.shared
    private var policy: QueuePolicyController { QueuePolicyController.shared }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: "Fetchly").font(.headline)
                Spacer()
                Text(t("menubar.downloads", ["count": "\(stats.activeDownloadCount)"]))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)
            if let summary = policy.summary {
                Label(summary, systemImage: policy.holds.isEmpty ? "tortoise" : "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
            }
            if stats.activeDownloads.contains(where: { $0.status == .downloading }) {
                TotalSpeedChart()
                    .frame(height: 32)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
            TorrentUploadLine()
            Divider()
            downloads
            Divider()
            footer
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var downloads: some View {
        if stats.activeDownloads.isEmpty {
            Label(t("menubar.noDownloads"), systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        } else {
            VStack(spacing: 2) {
                ForEach(stats.activeDownloads.prefix(MenuBarPanelView.listedLimit)) { download in
                    DownloadRow(download: download)
                }
                if stats.activeDownloads.count > MenuBarPanelView.listedLimit {
                    Text(t("menubar.more", ["count": "\(stats.activeDownloads.count - MenuBarPanelView.listedLimit)"]))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.top, 2)
                }
            }
            .padding(6)
        }
    }

    private var footer: some View {
        HStack(spacing: 2) {
            footerButton(t("menubar.show"), systemImage: "macwindow") { WindowPresenter.showMainWindow() }
            footerButton(t("menubar.settings"), systemImage: "gearshape") { WindowPresenter.showSettings() }
            footerButton(t("menu.checkForUpdates"), systemImage: "arrow.triangle.2.circlepath") { AppUpdater.checkForUpdates() }
            footerButton(
                t(policy.slowManual ? "menubar.slowOff" : "menubar.slowOn"),
                systemImage: policy.slowManual ? "tortoise.fill" : "tortoise",
                highlighted: policy.slowManual
            ) { policy.setSlowManual(!policy.slowManual) }
            Spacer()
            footerButton(t("menubar.quitApp"), systemImage: "power") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func footerButton(
        _ title: String, systemImage: String, highlighted: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13))
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(highlighted ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        .help(title)
        .accessibilityLabel(title)
    }
}

/// The last minute of speed over every download, read once a second.
private struct TotalSpeedChart: View {
    @State private var values: [Double] = []

    var body: some View {
        SpeedChart(values: values, showsAxis: false)
            .task {
                while !Task.isCancelled {
                    values = await AppServices.downloadManager.totalSpeedHistory()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

/// What the torrents send, and how many are seeding; nothing while no
/// torrent is in the session.
private struct TorrentUploadLine: View {
    @State private var upload = 0
    @State private var seeding = 0

    var body: some View {
        // A stack, unlike an empty group, is there while it shows nothing,
        // so its task runs.
        VStack(spacing: 0) {
            if upload > 0 || seeding > 0 {
                Text([
                    t("queue.uploadSpeed", ["speed": DownloadProgress.formatBytes(Double(upload)) + "/s"]),
                    seeding > 0 ? t("menubar.seeding", ["count": "\(seeding)"]) : nil,
                ].compactMap { $0 }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
        }
        .task {
            while !Task.isCancelled {
                upload = await AppServices.downloadManager.torrentUploadRate()
                seeding = await AppServices.downloadManager.seedingTorrents().count
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// One download in progress, waiting for a slot or paused; opens the list on its row.
private struct DownloadRow: View {
    let download: Download
    @State private var isHovered = false

    var body: some View {
        Button {
            StatusBarController.shared.closePanel()
            AppNavigationState.shared.selectedSection = .transfers(.all)
            AppNavigationState.shared.pendingTransferSelection = download.id
            WindowPresenter.showMainWindow()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(download.status == .downloading ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: download.title.isEmpty ? download.url : download.title).lineLimit(1)
                    // The list's bar, as far as the engine's percent tells.
                    if download.status == .downloading, let id = download.id,
                       let progress = DownloadEventCenter.shared.progressById[id] {
                        SegmentBar(fill: .fraction(progress.percentValue / 100))
                            .accessibilityHidden(true)
                    }
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(isHovered ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var symbol: String {
        switch download.status {
        case .downloading, .finishing: return "arrow.down.circle.fill"
        case .paused: return "pause.circle"
        default: return "clock"
        }
    }

    /// The live percentage and speed while it downloads; paused or waiting
    /// otherwise.
    private var detail: String {
        if download.status == .paused { return t("queue.paused") }
        if download.status == .finishing { return t("queue.finishing") }
        guard download.status == .downloading else { return t("menubar.waiting") }
        guard let id = download.id, let progress = DownloadEventCenter.shared.progressById[id] else { return t("menubar.starting") }
        return [progress.percent, progress.speed].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
