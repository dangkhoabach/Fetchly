import FetchlyCore
import SwiftUI

/// Home's "Grab a site" sheet: reads a page and the pages it links to, lists
/// the files found and downloads the ones chosen.
struct SiteGrabberView: View {
    @State private var viewModel = SiteGrabberViewModel()
    @Environment(\.dismiss) private var dismiss

    private static let kindOrder: [SiteFile.Kind] = [.images, .documents, .media, .archives, .pages, .other]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("siteGrab.title")).font(.headline)
            Text(t("siteGrab.help")).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                TextField(t("siteGrab.addressPlaceholder"), text: $viewModel.address)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !viewModel.scanning { viewModel.scan() } }
                if viewModel.scanning {
                    Button(t("siteGrab.stop")) { viewModel.stop() }
                } else {
                    Button(t("siteGrab.scan")) { viewModel.scan() }
                        .disabled(viewModel.address.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            HStack(spacing: 16) {
                Picker(t("siteGrab.depth"), selection: $viewModel.depth) {
                    ForEach(0...5, id: \.self) { depth in
                        Text(depthLabel(depth)).tag(depth)
                    }
                }
                .fixedSize()
                Toggle(t("siteGrab.sameSite"), isOn: $viewModel.sameSite)
            }
            .disabled(viewModel.scanning)

            if viewModel.scanning || viewModel.scanned {
                HStack(spacing: 8) {
                    if viewModel.scanning { ProgressView().controlSize(.small) }
                    Text(t("siteGrab.progress", [
                        "pages": "\(viewModel.progress?.pagesRead ?? 0)",
                        "files": "\(viewModel.progress?.filesFound ?? 0)",
                    ]))
                    .font(.callout).foregroundStyle(.secondary)
                }
            }

            if !viewModel.files.isEmpty {
                kindToggles
                fileList
                HStack {
                    Button(t("siteGrab.chooseAll")) { viewModel.chooseAll(true) }
                    Button(t("siteGrab.chooseNone")) { viewModel.chooseAll(false) }
                }
                .controlSize(.small)
            }

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.callout)
            }

            LabeledContent(t("siteGrab.folder")) {
                HStack {
                    Text(verbatim: viewModel.outputDir).lineLimit(1).truncationMode(.middle)
                    Button(t("feeds.chooseFolder")) {
                        if let picked = OutputDirWarningView.pickOutputDir(current: viewModel.outputDir) {
                            viewModel.outputDir = picked
                        }
                    }
                }
            }
            Text(t("siteGrab.folderHelp")).font(.caption).foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button(t("settings.cancel")) {
                    viewModel.stop()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(t("siteGrab.download", ["count": "\(viewModel.chosenShown.count)"])) {
                    Task {
                        if await viewModel.download() {
                            AppNavigationState.shared.selectedSection = .transfers(.all)
                            dismiss()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(viewModel.scanning || viewModel.starting || viewModel.chosenShown.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onDisappear { viewModel.stop() }
    }

    private var kindToggles: some View {
        HStack(spacing: 12) {
            ForEach(Self.kindOrder.filter { viewModel.count($0) > 0 }, id: \.self) { kind in
                Toggle(isOn: Binding(
                    get: { viewModel.kinds.contains(kind) },
                    set: { on in
                        if on { viewModel.kinds.insert(kind) } else { viewModel.kinds.remove(kind) }
                    }
                )) {
                    Text(verbatim: "\(t("siteGrab.kind.\(kind.rawValue)")) (\(viewModel.count(kind)))")
                }
            }
        }
    }

    private var fileList: some View {
        List(viewModel.shown) { file in
            Toggle(isOn: Binding(
                get: { viewModel.chosen.contains(file.url) },
                set: { on in
                    if on { viewModel.chosen.insert(file.url) } else { viewModel.chosen.remove(file.url) }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: file.name).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: file.folder).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
            }
        }
        .listStyle(.bordered)
        .frame(height: 220)
    }

    private func depthLabel(_ depth: Int) -> String {
        switch depth {
        case 0: t("siteGrab.depthPageOnly")
        case 1: t("siteGrab.depthOne")
        default: t("siteGrab.depthMany", ["count": "\(depth)"])
        }
    }
}
