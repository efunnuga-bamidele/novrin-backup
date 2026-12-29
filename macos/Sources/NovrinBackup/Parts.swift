import AppKit
import BackupCore
import NovrinUI
import SwiftUI

/// Two modules have this one; here it is the core's.
typealias Progress = BackupCore.Progress

/// The colours of the panes. The window around them keeps the family's colours; the panes are paper in light and dark glass in dark.
struct Skin: Equatable {
    let isLight: Bool
    static let light = Skin(isLight: true), dark = Skin(isLight: false)
    var ink: Color { isLight ? Tone.ink : .white }
    var soft: Color { isLight ? Tone.inkSecondary : .white.opacity(0.78) }
    var faint: Color { isLight ? Tone.ink.opacity(0.1) : .white.opacity(0.15) }
    var alarm: Color { isLight ? Color(hex: 0xA84300) : Tone.warning }
    var good: Color { isLight ? Color(hex: 0x23703A) : Color(hex: 0xB6FF9A) }
    func accent(_ p: Palette) -> Color { isLight ? p.main : p.bright }
}
private struct SkinKey: EnvironmentKey { static let defaultValue = Skin.dark }
extension EnvironmentValues { var skin: Skin { get { self[SkinKey.self] } set { self[SkinKey.self] = newValue } } }

struct PaneBack: ViewModifier {
    @Environment(\.skin) private var skin
    @Environment(\.palette) private var palette
    func body(content: Self.Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content.foregroundStyle(skin.ink)
            .background { if skin.isLight { shape.fill(Tone.paper) } else { shape.fill(palette.dark.opacity(0.5)).overlay(shape.fill(.white.opacity(0.07))).overlay(shape.strokeBorder(Tone.edge)) } }
            .clipShape(shape)
            .environment(\.colorScheme, skin.isLight ? .light : .dark).tint(skin.accent(palette))
    }
}
struct Pane<Content: View>: View {
    var title: String?
    @ViewBuilder let content: Content
    @Environment(\.skin) private var skin
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title { Text(verbatim: title).font(.system(size: 13, weight: .medium)).foregroundStyle(skin.soft).accessibilityAddTraits(.isHeader) }
            content
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .topLeading).modifier(PaneBack())
    }
}
struct Note: View {
    let text: String
    @Environment(\.skin) private var skin
    init(_ text: String) { self.text = text }
    var body: some View { Text(verbatim: text).font(.system(size: 12.5)).foregroundStyle(skin.soft).fixedSize(horizontal: false, vertical: true) }
}
struct PaneButton: ViewModifier {
    @Environment(\.skin) private var skin
    func body(content: Self.Content) -> some View { if skin.isLight { content.buttonStyle(PaperButton()) } else { content.buttonStyle(.chip) } }
}
/// The one thing to do next.
struct MainButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.palette) private var palette
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold)).lineLimit(1).foregroundStyle(.white).padding(.horizontal, 16).frame(height: 32)
            .background(configuration.isPressed ? palette.deep : palette.main, in: .rect(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.35))).opacity(enabled ? 1 : 0.45)
    }
}
/// Something that lasts until it is put right, or is dismissed.
struct Banner: View {
    let text: String
    var dismiss: (() -> Void)?
    @Environment(\.palette) private var palette
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Tone.warning).accessibilityHidden(true)
            Text(verbatim: text).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let dismiss { Button("Dismiss", action: dismiss).buttonStyle(.chip) }
        }
        .padding(.horizontal, 16).padding(.vertical, 10).background(palette.dark.opacity(0.65), in: .rect(cornerRadius: 12)).padding(.horizontal, 24)
    }
}
struct Hint: View {
    let text: String
    var isBad = true
    @Environment(\.skin) private var skin
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: isBad ? "exclamationmark.triangle.fill" : "info.circle").accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13, weight: .medium)).foregroundStyle(isBad ? skin.alarm : skin.soft)
    }
}
/// Content whose height depends on its width gets the width told, so that a scroll bar that comes and goes cannot start a loop.
struct SteadyScroll<Content: View>: View {
    var most = Double.infinity, side = 24.0
    @ViewBuilder let content: (Double) -> Content
    var body: some View {
        GeometryReader { g in
            let width = min(most, max(100, g.size.width - 2 * side))
            ScrollView { content(width).frame(width: width).padding(.bottom, 24).frame(width: max(100, g.size.width)) }
        }
    }
}
/// A page's heading and its panes.
struct Scroll<Content: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let content: Content
    var body: some View {
        SteadyScroll(most: 940) { _ in VStack(spacing: 14) { PageHead(title, note: note).padding(.bottom, 4); content } }
    }
}
struct SettingLine<Control: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let control: Control
    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.system(size: 14, weight: .medium))
                if let note { Note(note) }
            }
            Spacer(minLength: 8)
            control
        }
        .frame(minHeight: 34)
    }
}
final class ActionItem: NSMenuItem {
    private let run: @MainActor () -> Void
    init(_ title: String, key: String = "", _ flags: NSEvent.ModifierFlags = .command, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(go), keyEquivalent: key)
        keyEquivalentModifierMask = flags
        target = self
    }
    required init(coder: NSCoder) { fatalError("not from a file") }
    @objc @MainActor private func go() { run() }
}

/// A field for a password, on paper and on glass.
struct SecretField: View {
    let title: String
    @Binding var text: String
    var isPlain = false
    @Environment(\.skin) private var skin
    var body: some View {
        Group { if isPlain { TextField(title, text: $text) } else { SecureField(title, text: $text) } }
            .textFieldStyle(.plain).font(.system(size: 14)).padding(.horizontal, 10).frame(height: 32)
            .background(skin.faint, in: .rect(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(skin.soft.opacity(0.5)))
    }
}
/// The frame of every sheet.
struct SheetBox<Content: View>: View {
    let title: String
    var width = 560.0
    @ViewBuilder let content: Content
    @Environment(\.skin) private var skin
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: title).font(.system(size: 20, weight: .medium)).accessibilityAddTraits(.isHeader)
            content
        }
        .padding(24).frame(width: width, alignment: .topLeading)
        .foregroundStyle(skin.ink).background(skin.isLight ? Tone.paper : Color(hex: 0x14204A))
        .environment(\.colorScheme, skin.isLight ? .light : .dark).environment(\.palette, .blue).tint(skin.accent(.blue))
    }
}
extension Int64 { var size: String { formatted(.byteCount(style: .file)) } }
extension UInt64 { var size: String { Int64(clamping: self).size } }
extension Date {
    /// “Today, 14:02” or “12 June 2026, 14:02”.
    var words: String {
        let c = Calendar.current, t = formatted(date: .omitted, time: .shortened)
        if c.isDateInToday(self) { return "today, \(t)" }
        if c.isDateInYesterday(self) { return "yesterday, \(t)" }
        if c.isDateInTomorrow(self) { return "tomorrow, \(t)" }
        return formatted(date: .long, time: .shortened)
    }
}
extension String { var start: String { prefix(1).uppercased() + dropFirst() } }
func brief(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
