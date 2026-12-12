import FetchlyCore
import SwiftUI

/// Under the list: what comes in and goes out now, the last minute of it,
/// how many download, slow mode, and the room left where files are saved.
/// Read once a second while the list is on screen.
struct TransferStatusBar: View {
    @State private var history: [Double] = []
    @State private var upload = 0
    @State private var free: Int64?
    private var policy: QueuePolicyController { QueuePolicyController.shared }
    private var active: Int { DownloadListStore.shared.transferring.count }

    var body: some View {
        HStack(spacing: 12) {
            rate("arrow.down", Double(history.last ?? 0), t("statusBar.download"))
            rate("arrow.up", Double(upload), t("statusBar.upload"))
            // The chart gives up its width before any text does, when the
            // inspector leaves the list narrow.
            SpeedChart(values: history, showsAxis: false)
                .frame(minWidth: 0, maxWidth: 120)
                .frame(height: 16)
                .accessibilityHidden(true)
            if active > 0 {
                Text(t("statusBar.active", ["count": "\(active)"]))
                    .fixedSize()
            }
            Spacer()
            Button {
                policy.setSlowManual(!policy.slowManual)
            } label: {
                Image(systemName: policy.slowManual ? "tortoise.fill" : "tortoise")
                    .foregroundStyle(policy.slowManual ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            .buttonStyle(.plain)
            .help(t(policy.slowManual ? "menubar.slowOff" : "menubar.slowOn"))
            .accessibilityLabel(t(policy.slowManual ? "menubar.slowOff" : "menubar.slowOn"))
            if let free {
                Text(t("statusBar.free", ["size": DownloadProgress.formatBytes(Double(free))]))
                    .fixedSize()
            }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .task {
            while !Task.isCancelled {
                history = await AppServices.downloadManager.totalSpeedHistory()
                upload = await AppServices.downloadManager.torrentUploadRate()
                free = DownloadManager.volumeFreeSpace(AppSettings.ensureOutputDir())
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func rate(_ symbol: String, _ bytes: Double, _ name: String) -> some View {
        Label(DownloadProgress.formatBytes(bytes) + "/s", systemImage: symbol)
            .labelStyle(.titleAndIcon)
            .fixedSize()
            .accessibilityLabel(name)
            .accessibilityValue(DownloadProgress.formatBytes(bytes) + "/s")
    }
}
