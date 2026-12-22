import AppKit
import SwiftUI

/// The app's own colours, taken from the sky of its icon, in a light and a
/// dark version. Text on any of the surfaces reads at 4.5:1 or better.
///
/// `AccentColor` in the asset catalog stays the mid sky the system's controls
/// need under their white text; these are for what the app draws itself.
enum Theme {
    static let window = dynamic(0xF8FAFB, 0x121517)
    static let sidebar = dynamic(0xEEF2F4, 0x171C1F)
    static let card = dynamic(0xFFFFFF, 0x1C2124)
    static let line = dynamic(0xDEE4E8, 0x2C3135)
    /// Behind a short fact, such as how many formats there are.
    static let chip = dynamic(0xECF0F3, 0x272C30)

    static let text = dynamic(0x161D22, 0xF3F4F6)
    static let secondary = dynamic(0x3D474D, 0xC8CDD0)
    static let tertiary = dynamic(0x5A656C, 0x9CA5AB)

    /// Links, icons and lines.
    static let accent = dynamic(0x0A6590, 0x4CC9F8)
    /// Under an icon or a selected card.
    static let accentSoft = dynamic(0xDBF3FE, 0x23343C)
    /// The main button and the blocks of a file that are in, with `onFill`
    /// for text on it.
    static let fill = dynamic(0x38BDF8, 0x4CC9F8)
    static let onFill = dynamic(0x03202E, 0x03202E)

    /// The blocks of a file still to come, and those arriving now.
    static let blockEmpty = dynamic(0xD8DFE4, 0x32393E)
    static let blockLive = dynamic(0x0B4F73, 0xD5F3FF)

    static let good = dynamic(0x166534, 0x4ADE80)
    static let goodSoft = dynamic(0xDCFCE7, 0x1B3326)
    static let warning = dynamic(0x9A4B00, 0xFBBF24)
    static let warningSoft = dynamic(0xFEF3DC, 0x322A18)
    static let bad = dynamic(0xB42318, 0xFF8A80)

    static let cardRadius: CGFloat = 16

    static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1
            )
        })
    }
}

extension View {
    /// A surface things sit on, with the line around it.
    func card(radius: CGFloat = Theme.cardRadius, selected: Bool = false) -> some View {
        background(selected ? Theme.accentSoft : Theme.card, in: RoundedRectangle(cornerRadius: radius))
            .overlay(
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(selected ? Theme.accent : Theme.line, lineWidth: selected ? 1.5 : 1)
            )
    }

    /// Keeps a scrolling page from running up behind the page's name, which
    /// has nothing around it to be read against. A scroll view goes under the
    /// title bar only while it touches it.
    func staysBelowTitle() -> some View { padding(.top, 1) }

    /// A form whose sections are the app's cards, as wide as the other pages.
    /// The system's grouped form paints gray groups of its own whatever row
    /// background it is given; macOS 14 can't take a form apart, so it keeps
    /// that one.
    @ViewBuilder
    func cardForm() -> some View {
        if #available(macOS 15, *) {
            ScrollView { formStyle(CardForm()) }.staysBelowTitle()
        } else {
            formStyle(.grouped).scrollContentBackground(.hidden)
        }
    }

    /// The one main action of a screen: Liquid Glass in the app's sky on
    /// macOS 26, the system's prominent button before it.
    @ViewBuilder
    func mainButtonStyle() -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glassProminent).tint(Theme.fill)
        } else {
            buttonStyle(.borderedProminent)
        }
    }

    /// Every other button with a border.
    @ViewBuilder
    func quietButtonStyle() -> some View {
        if #available(macOS 26.0, *) {
            // Without its own, the glass takes the tint around it and fills in.
            buttonStyle(.glass).tint(nil as Color?)
        } else {
            buttonStyle(.bordered)
        }
    }
}

/// The words on a main button: dark on the sky of macOS 26's glass, the
/// system's own white on the darker accent before it.
struct MainButtonLabel: View {
    let title: String
    var systemImage: String?
    /// Where there is no room for the words; they stay for VoiceOver.
    var iconOnly = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Group {
            if let systemImage {
                if iconOnly {
                    Label(title, systemImage: systemImage).labelStyle(.iconOnly)
                } else {
                    Label(title, systemImage: systemImage).labelStyle(.titleAndIcon)
                }
            } else {
                Text(title)
            }
        }
        .fontWeight(.semibold)
        .modifier(OnFill(isEnabled: isEnabled))
    }

    private struct OnFill: ViewModifier {
        let isEnabled: Bool

        func body(content: Content) -> some View {
            if #available(macOS 26.0, *), isEnabled {
                content.foregroundStyle(Theme.onFill)
            } else {
                content
            }
        }
    }
}

/// An icon on a soft square of the accent, at the start of a card.
struct IconTile: View {
    let systemImage: String
    var size: CGFloat = 44
    var lit = true

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.43, weight: .medium))
            .foregroundStyle(lit ? Theme.accent : Theme.tertiary)
            .frame(width: size, height: size)
            .background(lit ? Theme.accentSoft : Theme.chip, in: RoundedRectangle(cornerRadius: size * 0.3))
            .accessibilityHidden(true)
    }
}

/// A short fact beside a title.
struct Chip: View {
    let text: String
    var systemImage: String?
    var color = Theme.secondary
    var background = Theme.chip

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(color)
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(background, in: RoundedRectangle(cornerRadius: 7))
    }
}

/// A small button with only an icon, as at the end of a row.
struct IconButton: View {
    let label: String
    let systemImage: String
    let tint: Color?
    let action: () -> Void
    @State private var isHovered = false

    init(_ label: String, _ systemImage: String, tint: Color? = nil, action: @escaping () -> Void) {
        self.label = label
        self.systemImage = systemImage
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint ?? (isHovered ? Theme.text : Theme.secondary))
                .frame(width: 28, height: 28)
                .background(isHovered ? Theme.chip : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

@available(macOS 15, *)
private struct CardForm: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(sections: configuration.content) { section in
                VStack(alignment: .leading, spacing: 9) {
                    if !section.header.isEmpty {
                        section.header
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .accessibilityAddTraits(.isHeader)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(section.content) { row in
                            row
                                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                                .padding(.vertical, 8)
                            if row.id != section.content.last?.id {
                                Rectangle().fill(Theme.line).frame(height: 1)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
                    .card()
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 6)
        .padding(.bottom, 22)
        .labeledContentStyle(CardRow())
        .toggleStyle(CardRowSwitch())
        .textFieldStyle(.roundedBorder)
    }
}

/// The name at the start of the line, its value or control at the end.
private struct CardRow: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            // The color is on the name alone: around a menu it darkens the menu.
            configuration.label.foregroundStyle(Theme.text)
            Spacer(minLength: 0)
            configuration.content
        }
    }
}

private struct CardRowSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            // The switch says it.
            configuration.label.foregroundStyle(Theme.text).accessibilityHidden(true)
            Spacer(minLength: 0)
            Toggle(configuration).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

/// A picker as a form's row; on its own, a picker sits right beside its name.
struct RowPicker<Selection: Hashable, Content: View>: View {
    let title: String
    @Binding var selection: Selection
    @ViewBuilder var content: () -> Content

    init(_ title: String, selection: Binding<Selection>, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        _selection = selection
        self.content = content
    }

    var body: some View {
        LabeledContent(title) {
            Picker(title, selection: $selection, content: content).labelsHidden().fixedSize()
        }
    }
}
