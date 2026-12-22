import FetchlyCore
import SwiftUI

/// One of the few choices of quality, as a large tile.
struct QualityTile: View {
    let choice: QualityChoice
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    RadioMark(isSelected: isSelected)
                    Text(verbatim: name).font(.system(size: 17, weight: .bold)).foregroundStyle(Theme.text)
                }
                Text(verbatim: note).font(.system(size: 12.5)).foregroundStyle(Theme.secondary)
                Text(verbatim: choice.size.map { Figures.size($0) } ?? t("add.sizeUnknown"))
                    .font(.system(size: 12.5)).foregroundStyle(Theme.tertiary).monospacedDigit()
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .card(radius: 14, selected: isSelected)
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var name: String {
        if choice.isAudio { return t("home.format.audio") }
        return choice.pictureName ?? choice.format.formatNote ?? choice.format.ext.uppercased()
    }

    /// "60 fps, best picture".
    private var note: String {
        let format = choice.format
        if choice.isAudio { return format.ext.uppercased() + ", " + t("add.bestSound") }
        let facts = [
            format.fps.map { "\(Int($0.rounded())) fps" },
            choice.isBest ? t("add.bestPicture") : choice.playsAnywhere ? t("add.playsAnywhere") : nil,
        ].compactMap { $0 }
        return facts.isEmpty ? format.ext.uppercased() : facts.joined(separator: ", ")
    }
}

struct RadioMark: View {
    let isSelected: Bool

    var body: some View {
        Circle()
            .strokeBorder(isSelected ? Theme.accent : Theme.tertiary, lineWidth: 1.5)
            .overlay { if isSelected { Circle().fill(Theme.accent).padding(4) } }
            .frame(width: 15, height: 15)
            .accessibilityHidden(true)
    }
}

/// One line of the card under a link: an icon, a name and what is set.
struct AddRow<Content: View>: View {
    let icon: String
    let title: String
    var isFirst = false
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 12) {
            Group {
                Image(systemName: icon).font(.system(size: 14)).frame(width: 20).accessibilityHidden(true)
                Text(title).lineLimit(1).frame(width: 92, alignment: .leading)
            }
            .foregroundStyle(Theme.tertiary)
            content
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(minHeight: 48)
        .overlay(alignment: .top) {
            if !isFirst { Rectangle().fill(Theme.line).frame(height: 1) }
        }
    }
}

/// The folder a download goes to, with a button to pick another.
struct SaveToRow: View {
    let folder: String
    let choose: (String) -> Void

    var body: some View {
        AddRow(icon: "folder", title: t("add.saveTo"), isFirst: true) {
            Text(verbatim: shown)
                .fontWeight(.semibold)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(folder)
            Spacer(minLength: 8)
            Button(t("add.change")) {
                if let picked = OutputDirWarningView.pickOutputDir(current: folder) { choose(picked) }
            }
            .quietButtonStyle()
            .buttonBorderShape(.capsule)
        }
    }

    /// "Downloads / Fetchly / Video", from the home folder when it is there.
    private var shown: String {
        let home = NSHomeDirectory() + "/"
        guard folder.hasPrefix(home) else { return folder }
        return folder.dropFirst(home.count).split(separator: "/").joined(separator: " / ")
    }
}

/// Says when a download is larger than the room left once Settings' minimum
/// is kept free.
struct RoomWarning: View {
    let size: Int64?
    let free: Int64?

    var body: some View {
        if let size, let free, case let room = free - (AppSettings.minimumFreeBytes() ?? 0), size > room {
            Label(
                room > 0
                    ? t("home.fileNoRoom", ["size": Figures.size(size), "free": Figures.size(room)])
                    : t("home.fileNoRoomAtAll"),
                systemImage: "externaldrive.badge.exclamationmark"
            )
            .font(.caption)
            .foregroundStyle(Theme.warning)
        }
    }
}
