import FetchlyCore
import SwiftUI

/// The Add sheet's "Grab a site" tab: reads a page and the pages it links
/// to, lists the files found; the sheet's footer downloads the ones chosen.
struct SiteGrabberView: View {
    @Bindable var viewModel: SiteGrabberViewModel

    private static let kindOrder: [SiteFile.Kind] = [.images, .documents, .media, .archives, .pages, .other]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("siteGrab.help")).font(.callout).foregroundStyle(Theme.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                TextField(t("siteGrab.addressPlaceholder"), text: $viewModel.address)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !viewModel.scanning { viewModel.scan() } }
                if viewModel.scanning {
                    Button(t("siteGrab.stop")) { viewModel.stop() }.quietButtonStyle()
                } else {
                    Button(t("siteGrab.scan")) { viewModel.scan() }.quietButtonStyle()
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
                    .font(.callout).foregroundStyle(Theme.tertiary)
                }
            }

            if !viewModel.files.isEmpty {
                kindToggles
                fileList
                HStack {
                    Button(t("siteGrab.chooseAll")) { viewModel.chooseAll(true) }.quietButtonStyle()
                    Button(t("siteGrab.chooseNone")) { viewModel.chooseAll(false) }.quietButtonStyle()
                }
                .controlSize(.small)
            }

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage).foregroundStyle(Theme.bad).font(.callout)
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
            Text(t("siteGrab.folderHelp")).font(.caption).foregroundStyle(Theme.tertiary)
        }
        .padding(.horizontal, 24)
        .padding(.top, 2)
        .padding(.bottom, 20)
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
                    Text(verbatim: file.folder).font(.caption).foregroundStyle(Theme.tertiary)
                        .lineLimit(1).truncationMode(.head)
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .frame(height: 260)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .card(radius: 14)
    }

    private func depthLabel(_ depth: Int) -> String {
        switch depth {
        case 0: t("siteGrab.depthPageOnly")
        case 1: t("siteGrab.depthOne")
        default: t("siteGrab.depthMany", ["count": "\(depth)"])
        }
    }
}
