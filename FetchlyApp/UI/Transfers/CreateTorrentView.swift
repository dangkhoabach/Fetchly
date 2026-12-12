import FetchlyCore
import SwiftUI

/// File › Create Torrent: a file or a folder, its trackers and web seeds,
/// then a .torrent file to share.
struct CreateTorrentView: View {
    @State private var viewModel = CreateTorrentViewModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("createTorrent.title")).font(.headline)
            Form {
                LabeledContent(t("createTorrent.source")) {
                    HStack {
                        TextField(t("createTorrent.source"), text: $viewModel.sourcePath, prompt: Text(t("createTorrent.sourcePrompt")))
                            .labelsHidden()
                        Button(t("createTorrent.choose")) { viewModel.chooseSource() }
                    }
                }
                LabeledContent(t("createTorrent.trackers")) {
                    TextEditor(text: $viewModel.trackersText)
                        .font(.system(.callout, design: .monospaced))
                        .frame(height: 80)
                        .accessibilityLabel(t("createTorrent.trackers"))
                }
                Text(t("createTorrent.trackersHint")).font(.caption).foregroundStyle(.secondary)
                LabeledContent(t("createTorrent.webSeeds")) {
                    TextEditor(text: $viewModel.webSeedsText)
                        .font(.system(.callout, design: .monospaced))
                        .frame(height: 44)
                        .accessibilityLabel(t("createTorrent.webSeeds"))
                }
                TextField(t("createTorrent.comment"), text: $viewModel.comment)
                Picker(t("createTorrent.pieceSize"), selection: $viewModel.pieceSize) {
                    ForEach(CreateTorrentViewModel.pieceSizes, id: \.self) { size in
                        Text(verbatim: size == 0 ? t("createTorrent.pieceSizeAuto") : Self.sizeText(size)).tag(size)
                    }
                }
                Toggle(t("createTorrent.private"), isOn: $viewModel.isPrivate)
                Toggle(t("createTorrent.startSeeding"), isOn: $viewModel.startSeeding)
            }
            .disabled(viewModel.creating)

            if let progress = viewModel.progress {
                ProgressView(value: progress) {
                    Text(t("createTorrent.hashing", ["percent": "\(Int(progress * 100))"])).font(.callout)
                }
            }
            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                if viewModel.creating {
                    Button(t("siteGrab.stop")) { viewModel.stop() }
                } else {
                    Button(t("settings.cancel")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                Button(t("createTorrent.create")) {
                    Task {
                        if await viewModel.create() { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(viewModel.sourcePath.trimmingCharacters(in: .whitespaces).isEmpty || viewModel.creating)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onDisappear { viewModel.stop() }
    }

    private static func sizeText(_ bytes: Int) -> String {
        bytes >= 1 << 20 ? "\(bytes >> 20) MiB" : "\(bytes >> 10) KiB"
    }
}
