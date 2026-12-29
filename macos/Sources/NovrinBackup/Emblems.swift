import NovrinUI
import SwiftUI

extension Emblem {
    /// The app itself: states lying over each other, clear at 16 pixels too.
    static let app = Emblem(light: 0xC4E6FF, middle: 0x2A7FDC, dark: 0x0E2A72, body: circle, marks: [
        .init("M120 56L186 88L120 120L54 88Z"), .init("M58 122L120 152L182 122", stroke: 13, opacity: 0.85), .init("M66 156L120 182L174 156", stroke: 11, opacity: 0.6),
    ])
    static let restore = Emblem(light: 0xB8FFF2, middle: 0x1F9C90, dark: 0x0A4650, body: square, marks: [.init("M76 96A54 54 0 1 1 68 136", stroke: 14), .init("M72 58V98H112", stroke: 14), .init("M120 94V124L142 138", stroke: 11, opacity: 0.75)])
    static let tests = Emblem(light: 0xD6FFC4, middle: 0x3F9A4A, dark: 0x0F4423, body: folded, marks: [.init("M74 128L106 160L168 88", stroke: 18)])
}
enum Section: String, CaseIterable, Identifiable {
    case backup, restore, tests, settings
    var id: String { rawValue }
    var title: String { switch self { case .backup: "Backup"; case .restore: "Restore"; case .tests: "Tests"; case .settings: "Settings" } }
    var emblem: Emblem { switch self { case .backup: .app; case .restore: .restore; case .tests: .tests; case .settings: .settings } }
    var palette: Palette { switch self { case .backup: .blue; case .restore: .teal; case .tests: .green; case .settings: .indigo } }
}
