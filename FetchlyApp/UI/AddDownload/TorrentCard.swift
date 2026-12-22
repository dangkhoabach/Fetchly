import FetchlyCore
import SwiftUI

/// A torrent link before it starts: what it holds, the files to download
/// and how, and the folder it goes to. Download is in the sheet's footer.
struct TorrentCard: View {
    let offer: TorrentOffer
    @Bindable var viewModel: AddDownloadViewModel
    @State private var free: Int64?

    /// The files shown, without libtorrent's padding between them.
    private var shown: [Int] {
        offer.info.files.indices.filter { !offer.info.files[$0].isPad }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            VStack(spacing: 0) {
                SaveToRow(folder: viewModel.torrentOutputDir) { viewModel.torrentOutputDir = $0 }
                AddRow(icon: "list.number", title: t("add.order")) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t("home.torrentSequential")).foregroundStyle(Theme.text)
                        Text(t("home.torrentSequentialHint")).font(.caption).foregroundStyle(Theme.tertiary)
                    }
                    .padding(.vertical, 8)
                    Spacer(minLength: 8)
                    Toggle(t("home.torrentSequential"), isOn: $viewModel.torrentSequential)
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
            }
            .card(radius: 14)
            RoomWarning(size: viewModel.torrentWantedSize, free: free)
            if shown.count > 1 { fileList }
        }
        .task(id: viewModel.torrentOutputDir) { free = DownloadManager.volumeFreeSpace(viewModel.torrentOutputDir) }
    }

    private var header: some View {
        HStack(spacing: 14) {
            IconTile(systemImage: shown.count == 1 ? kind(of: offer.info.files[shown[0]].path).systemImage : "folder", size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: offer.info.name)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Text(summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.tertiary)
            }
        }
    }

    private func kind(of path: String) -> FileCategory {
        OrganizationStore.shared.rules.classify(fileName: path, url: "")
    }

    private var summary: String {
        var parts = [
            t("home.torrentFileCount", ["count": "\(shown.count)"]),
            // Without the padding, which is never written.
            Figures.size(shown.reduce(0) { $0 + offer.info.files[$1].size }),
        ]
        if offer.info.isPrivate { parts.append(t("home.torrentPrivate")) }
        return parts.joined(separator: " · ")
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(t("home.torrentChosen", [
                    "chosen": "\(shown.filter { viewModel.torrentPriorities[$0] > 0 }.count)",
                    "count": "\(shown.count)",
                    "size": Figures.size(viewModel.torrentWantedSize),
                ]))
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.tertiary)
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
                .padding(12)
            }
            .frame(maxHeight: 280)
            .card(radius: 14)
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
            Text(Figures.size(file.size))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.tertiary)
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
