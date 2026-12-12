import AppKit
import FetchlyCore
import SwiftUI
import UniformTypeIdentifiers

/// A torrent link before it starts: what it holds, the files to download
/// and how, and the folder it goes to.
struct TorrentCard: View {
    let offer: TorrentOffer
    @Bindable var viewModel: HomeViewModel

    /// The files shown, without libtorrent's padding between them.
    private var shown: [Int] {
        offer.info.files.indices.filter { !offer.info.files[$0].isPad }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                header
                Divider()
                LabeledContent(t("home.fileFolder")) {
                    HStack {
                        Text(verbatim: (viewModel.torrentOutputDir as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button(t("settings.browse")) {
                            if let picked = OutputDirWarningView.pickOutputDir(current: viewModel.torrentOutputDir) {
                                viewModel.torrentOutputDir = picked
                            }
                        }
                    }
                }
                roomWarning
                Toggle(isOn: $viewModel.torrentSequential) {
                    Text(t("home.torrentSequential"))
                    Text(t("home.torrentSequentialHint"))
                }
                if shown.count > 1 {
                    Divider()
                    fileList
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))

            HStack {
                Spacer()
                Button {
                    Task { await viewModel.downloadTorrent() }
                } label: {
                    if viewModel.starting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(t("home.download"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(viewModel.starting || viewModel.torrentWantedSize == 0)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: offer.info.name)
                    .font(.headline)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The file's own icon for a torrent of one file, a folder's otherwise.
    private var icon: NSImage {
        if shown.count == 1 {
            let name = offer.info.files[shown[0]].path
            return NSWorkspace.shared.icon(for: UTType(filenameExtension: (name as NSString).pathExtension) ?? .data)
        }
        return NSWorkspace.shared.icon(for: .folder)
    }

    private var summary: String {
        var parts = [
            t("home.torrentFileCount", ["count": "\(shown.count)"]),
            // Without the padding, which is never written.
            formatSize(shown.reduce(0) { $0 + offer.info.files[$1].size }),
        ]
        if offer.info.isPrivate { parts.append(t("home.torrentPrivate")) }
        return parts.joined(separator: " · ")
    }

    /// The space left once Settings' minimum is kept free.
    @ViewBuilder
    private var roomWarning: some View {
        let size = viewModel.torrentWantedSize
        if let free = DownloadManager.volumeFreeSpace(viewModel.torrentOutputDir),
           case let room = free - (AppSettings.minimumFreeBytes() ?? 0), size > room {
            Label(
                room > 0
                    ? t("home.fileNoRoom", [
                        "size": formatSize(size), "free": formatSize(room),
                    ])
                    : t("home.fileNoRoomAtAll"),
                systemImage: "externaldrive.badge.exclamationmark"
            )
            .font(.caption)
            .foregroundStyle(.orange)
        }
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(t("home.torrentChosen", [
                    "chosen": "\(shown.filter { viewModel.torrentPriorities[$0] > 0 }.count)",
                    "count": "\(shown.count)",
                    "size": formatSize(viewModel.torrentWantedSize),
                ]))
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button(t("home.torrentSelectAll")) { setAll(4) }
                Button(t("home.torrentSelectNone")) { setAll(0) }
            }
            .controlSize(.small)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(shown, id: \.self) { index in
                        row(index)
                    }
                }
            }
            .frame(maxHeight: 260)
        }
    }

    private func row(_ index: Int) -> some View {
        let file = offer.info.files[index]
        let chosen = Binding(
            get: { viewModel.torrentPriorities[index] > 0 },
            set: { viewModel.torrentPriorities[index] = $0 ? 4 : 0 }
        )
        let priority = Binding(
            get: { viewModel.torrentPriorities[index] },
            set: { viewModel.torrentPriorities[index] = $0 }
        )
        return HStack(spacing: 8) {
            Toggle(isOn: chosen) {
                Text(verbatim: displayPath(file.path))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: 8)
            Text(DownloadProgress.formatBytes(Double(file.size)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Picker(t("home.torrentPriority"), selection: priority) {
                Text(t("home.torrentPriorityNormal")).tag(UInt8(4))
                Text(t("home.torrentPriorityHigh")).tag(UInt8(7))
                // Only while skipped, so the menu shows something.
                if !chosen.wrappedValue { Text(t("home.torrentPrioritySkip")).tag(UInt8(0)) }
            }
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .disabled(!chosen.wrappedValue)
        }
        .padding(.vertical, 2)
    }

    /// Inside the torrent's own folder, which the header already names.
    private func displayPath(_ path: String) -> String {
        let prefix = offer.info.name + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    private func setAll(_ priority: UInt8) {
        for index in shown { viewModel.torrentPriorities[index] = priority }
    }
}
