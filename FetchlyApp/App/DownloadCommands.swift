import FetchlyCore
import SwiftUI

/// The download shown selected in the queue, for the Downloads menu.
struct SelectedDownloadKey: FocusedValueKey {
    typealias Value = Download
}

extension FocusedValues {
    var selectedDownload: Download? {
        get { self[SelectedDownloadKey.self] }
        set { self[SelectedDownloadKey.self] = newValue }
    }
}

/// File › Add Link (⌘N) and the Downloads menu.
struct DownloadCommands: Commands {
    @FocusedValue(\.selectedDownload) private var selected

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(t("menu.addLink")) {
                let navigation = AppNavigationState.shared
                navigation.selectedSection = .home
                navigation.linkFieldFocusTick += 1
                WindowPresenter.showMainWindow()
            }
            .keyboardShortcut("n", modifiers: .command)
            Button(t("menu.createTorrent")) {
                let navigation = AppNavigationState.shared
                navigation.selectedSection = .transfers(.all)
                navigation.showCreateTorrent = true
                WindowPresenter.showMainWindow()
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
        }
        CommandMenu(t("menu.downloads")) {
            Button(selected?.status == .paused ? t("queue.resume") : t("queue.pause")) {
                guard let selected else { return }
                Task { await TransfersViewModel.togglePause(selected) }
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!(selected.map { [.downloading, .queued, .paused].contains($0.status) } ?? false))
            Divider()
            Button(t("queue.pauseAll")) { Task { await AppServices.downloadManager.pauseAll() } }
            Button(t("queue.resumeAll")) { Task { await AppServices.downloadManager.resumeAll() } }
        }
    }
}
