import AppKit
import FetchlyCore
import SwiftUI

/// The menu bar panel, laid out as in the author's other menu bar apps: a
/// header with when it will be done, the speed, the downloads in progress, a
/// place to drop a link, and a footer with the app-level actions.
///
/// Text goes through `t()` rather than string literals: SwiftUI would
/// localize a literal against the *system* language, ignoring the language
/// picker in Settings that every other surface follows.
struct MenuBarPanelView: View {
    let state: MenuBarPanelState
    static let width: CGFloat = 360
    /// Past this many, the rest are counted, not listed.
    static let listedLimit = 6

    var body: some View {
        // Gone while the panel is closed, and its loops with it.
        Group {
            if state.isOpen { MenuBarPanelContent(isDropTarget: state.isDropTarget) }
        }
        .frame(width: Self.width)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            StatusBarController.shared.fitPanel(height: height)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.window)
    }
}

private struct MenuBarPanelContent: View {
    let isDropTarget: Bool
    @State private var figures = SpeedFigures()
    private let stats = MenuBarStatsViewModel.shared
    private var policy: QueuePolicyController { QueuePolicyController.shared }
    private var active: Int { stats.activeDownloadCount }
    private var seeding: Int { TransfersViewModel.shared.seedingIds.count }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: "Fetchly").font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.text)
                Spacer()
                if active > 0 {
                    Text(figures.status(active: active))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)
            if let summary = policy.summary {
                Label(summary, systemImage: policy.holds.isEmpty ? "tortoise" : "pause.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.warning)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
            }
            VStack(spacing: 10) {
                if active > 0 { speed }
                downloads
                dropZone
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
            Rectangle().fill(Theme.line).frame(height: 1)
            footer
        }
        .fixedSize(horizontal: false, vertical: true)
        .task { await figures.follow() }
        .task { await TransfersViewModel.shared.followSnapshots() }
    }

    private var speed: some View {
        ZStack(alignment: .top) {
            SpeedLine(values: figures.history)
                .padding(.top, 46)
                .accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline) {
                SpeedNumber(bytesPerSecond: figures.speed, size: 26)
                Spacer()
                uploadText
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
        }
        .frame(height: 96, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .card()
    }

    /// What the torrents send, and how many are seeding; nothing while no
    /// torrent is in the session.
    @ViewBuilder
    private var uploadText: some View {
        if figures.upload > 0 || seeding > 0 {
            Text([
                t("queue.uploadSpeed", ["speed": Figures.speed(Double(figures.upload))]),
                seeding > 0 ? t("menubar.seeding", ["count": "\(seeding)"]) : nil,
            ].compactMap { $0 }.joined(separator: " · "))
            .font(.system(size: 12))
            .foregroundStyle(Theme.secondary)
            .monospacedDigit()
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private var downloads: some View {
        if stats.activeDownloads.isEmpty {
            HStack {
                Label(t("menubar.noDownloads"), systemImage: "checkmark.circle")
                Spacer()
                uploadText
            }
            .font(.system(size: 13))
            .foregroundStyle(Theme.tertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        } else {
            VStack(spacing: 4) {
                ForEach(stats.activeDownloads.prefix(MenuBarPanelView.listedLimit)) { download in
                    DownloadRow(download: download)
                }
                if stats.activeDownloads.count > MenuBarPanelView.listedLimit {
                    Text(t("menubar.more", ["count": "\(stats.activeDownloads.count - MenuBarPanelView.listedLimit)"]))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                }
            }
        }
    }

    /// Takes a drop anywhere on the panel; a click pastes, as ⌘V does.
    private var dropZone: some View {
        Button { StatusBarController.shared.pasteLinks() } label: {
            HStack(spacing: 10) {
                Image(systemName: "link").font(.system(size: 13, weight: .medium)).accessibilityHidden(true)
                Text(t("menubar.drop")).font(.system(size: 12.5))
                Spacer(minLength: 0)
            }
            .foregroundStyle(isDropTarget ? Theme.accent : Theme.tertiary)
            .padding(.horizontal, 16)
            .frame(height: 44)
            .background(isDropTarget ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isDropTarget ? Theme.accent : Theme.tertiary.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(t("menubar.paste"))
    }

    private var footer: some View {
        HStack(spacing: 4) {
            IconButton(t("menubar.show"), "macwindow") { WindowPresenter.showMainWindow() }
            IconButton(
                t(policy.slowManual ? "menubar.slowOff" : "menubar.slowOn"), policy.slowManual ? "tortoise.fill" : "tortoise",
                tint: policy.slowManual ? Theme.warning : nil
            ) { policy.setSlowManual(!policy.slowManual) }
            IconButton(t("menubar.settings"), "gearshape") { WindowPresenter.showSettings() }
            IconButton(t("menu.checkForUpdates"), "arrow.triangle.2.circlepath") { AppUpdater.checkForUpdates() }
            Spacer()
            IconButton(t("menubar.quitApp"), "power") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
    }
}

/// One download in progress, waiting for a slot or paused; opens the list on
/// its row.
private struct DownloadRow: View {
    let download: Download
    @State private var isHovered = false

    private var hasGrid: Bool { [.downloading, .finishing, .paused].contains(download.status) }

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Button(action: open) {
                    HStack(spacing: 8) {
                        Text(verbatim: download.shownTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.text)
                        Spacer(minLength: 0)
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiary)
                            .monospacedDigit()
                            .layoutPriority(1)
                    }
                    .lineLimit(1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if download.status == .finishing {
                    // As wide as the button the other rows have.
                    Color.clear.frame(width: 28, height: 28)
                } else {
                    let isPaused = download.status == .paused
                    IconButton(t(isPaused ? "queue.resume" : "queue.pause"), isPaused ? "play.fill" : "pause.fill") {
                        Task { await TransfersViewModel.togglePause(download) }
                    }
                }
            }
            if hasGrid { TransferGrid(download: download, isSmall: true) }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, hasGrid ? 7 : 0)
        .background(isHovered ? Theme.chip.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .onHover { isHovered = $0 }
    }

    private func open() {
        StatusBarController.shared.closePanel()
        AppNavigationState.shared.selectedSection = .transfers(.all)
        AppNavigationState.shared.pendingTransferSelection = download.id
        WindowPresenter.showMainWindow()
    }

    /// How long still, or how far without that; paused or waiting otherwise.
    private var detail: String {
        switch download.status {
        case .paused: return t("queue.paused")
        case .finishing: return t("queue.finishing")
        case .downloading: break
        default: return t("menubar.waiting")
        }
        let live = LiveTransfer(download)
        if let seconds = live.progress?.secondsLeft { return TimeText.short(seconds) }
        return live.progress == nil ? t("menubar.starting") : live.facts.first ?? ""
    }
}
