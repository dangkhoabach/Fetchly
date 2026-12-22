import AppKit
import FetchlyCore
import SwiftUI

/// A finished file as a tile in the colours of its kind, with its size and
/// when it came. Its buttons show under the pointer and while it is selected.
struct FinishedTile: View {
    let download: Download
    let isSelected: Bool
    let actions: TransferRowActions
    @State private var size: Int64?
    @State private var isHovered = false

    private var viewModel: TransfersViewModel { .shared }
    private var category: FileCategory { OrganizationStore.shared.rules.category(of: download) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 12)
                .fill(category.tileBackground)
                .frame(height: 62)
                .overlay {
                    Image(systemName: category.systemImage)
                        .font(.system(size: 23))
                        .foregroundStyle(category.tileColor)
                }
                .overlay(alignment: .topLeading) {
                    if viewModel.isSeeding(download) {
                        Chip(text: t("queue.seeding"), systemImage: "arrow.up", background: Theme.card).padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if isHovered || isSelected { buttons }
                }
                .overlay {
                    if isSelected { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.accent, lineWidth: 2) }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: download.shownTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .truncationMode(.middle)
                    .help(download.shownTitle)
                Text(verbatim: facts).font(.system(size: 12)).foregroundStyle(Theme.tertiary).monospacedDigit()
            }
            .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu { TransferMenu(download: download, actions: actions) }
        .onDrag { dragItem }
        .task(id: download.outputPath) { size = await Self.size(of: download) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(download.shownTitle)
        .accessibilityValue(category.label + ", " + facts)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { open() }
        .accessibilityAction(named: t("library.reveal")) { reveal() }
        .accessibilityAction(named: t("library.delete"), actions.askDelete)
    }

    private var facts: String {
        [size.map { Figures.size($0) }, download.endedText].compactMap { $0 }.joined(separator: " · ")
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            if download.finishedFile != nil {
                IconButton(t("transfers.open"), "arrow.up.forward.square", action: open)
                IconButton(t("library.reveal"), "folder", action: reveal)
            }
            IconButton(t("library.delete"), "trash", action: actions.askDelete)
        }
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 9))
        .padding(5)
    }

    private func open() {
        if let file = download.finishedFile { viewModel.open(file.path) }
    }

    private func reveal() {
        if let file = download.finishedFile { viewModel.reveal(file.path) }
    }

    /// The file itself, for Finder and other apps; nothing when it is gone.
    private var dragItem: NSItemProvider {
        download.finishedFile.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider()
    }

    /// The file's size; a torrent's folder has only what was downloaded.
    private nonisolated static func size(of download: Download) async -> Int64? {
        if let path = download.outputPath,
           let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           attributes[.type] as? FileAttributeType == .typeRegular {
            return attributes[.size] as? Int64
        }
        guard let id = download.id, let progress = try? AppServices.downloadRepo.progress(id: id) else { return nil }
        return progress.total ?? progress.written
    }
}

private extension FileCategory {
    var tileBackground: Color {
        switch self {
        case .video, .application: Theme.dynamic(0xDDE5FF, 0x1B2A4A)
        case .audio: Theme.dynamic(0xEADFFF, 0x2C2340)
        case .document: Theme.dynamic(0xD0F3EA, 0x12352F)
        case .archive, .diskImage: Theme.dynamic(0xD3EFFC, 0x143042)
        case .other: Theme.chip
        }
    }

    var tileColor: Color {
        switch self {
        case .video, .application: Theme.dynamic(0x3247A6, 0xA9C0FF)
        case .audio: Theme.dynamic(0x6237B0, 0xCDB8FF)
        case .document: Theme.dynamic(0x0C6655, 0x86E4CF)
        case .archive, .diskImage: Theme.dynamic(0x0A5C84, 0x8BDCFB)
        case .other: Theme.tertiary
        }
    }
}
