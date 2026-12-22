import AppKit
import FetchlyCore
import SwiftUI

/// What a torrent row offers wherever it is shown: Queue, Seeding, Library.
@MainActor
enum TorrentActions {
    /// Asks for a folder, then moves the torrent's files there.
    static func chooseFolderAndMove(_ download: Download) {
        guard let id = download.id else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = t("torrent.moveHere")
        panel.message = t("torrent.moveMessage")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task {
            do {
                try await AppServices.downloadManager.moveTorrent(downloadId: id, to: folder.path)
            } catch {
                showError(t("torrent.moveFailed"), error)
            }
        }
    }

    static func recheck(_ download: Download) {
        guard let id = download.id else { return }
        Task { await AppServices.downloadManager.recheckTorrent(downloadId: id) }
    }

    static func startSeeding(_ download: Download) {
        guard let id = download.id else { return }
        Task { await AppServices.downloadManager.startSeeding(downloadId: id) }
    }

    static func showError(_ title: String, _ error: any Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = failureText("\(error)")
        alert.runModal()
    }
}

/// The torrent entries of a row's context menu; nothing for other rows.
struct TorrentMenuItems: View {
    let download: Download

    var body: some View {
        if download.kind == .torrent {
            Button(t("torrent.recheck")) { TorrentActions.recheck(download) }
            Button(t("torrent.move")) { TorrentActions.chooseFolderAndMove(download) }
            if download.status == .completed {
                Button(t("torrent.seedAgain")) { TorrentActions.startSeeding(download) }
            }
            Divider()
        }
    }
}

extension Download {
    /// The row's symbol by what it downloads.
    var kindSymbol: String {
        switch kind {
        case .http: "doc"
        case .media: "play.rectangle"
        case .torrent: "point.3.connected.trianglepath.dotted"
        }
    }
}

extension TorrentStatus {
    /// Uploaded for each byte of what was wanted.
    var ratio: Double {
        wanted > 0 ? Double(allTimeUpload) / Double(wanted) : 0
    }

    /// Two decimals with a point, like the sizes beside it.
    var ratioText: String {
        String(format: "%.2f", ratio)
    }
}
