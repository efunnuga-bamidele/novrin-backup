import NovrinUI
import SwiftUI

struct RootView: View {
    @Bindable var model: BackupModel
    private static let sections = Section.allCases.map { AppSection($0.rawValue, $0.title, emblem: $0.emblem, palette: $0.palette, atBottom: $0 == .settings) }
    private var skin: Skin { model.isLight ? .light : .dark }
    var body: some View {
        Shell(Self.sections, current: Binding { model.section.rawValue } set: { model.section = Section(rawValue: $0) ?? .backup }) { id in
            VStack(spacing: 10) {
                if let p = model.problem { Banner(text: p) }
                ForEach(Array(model.messages.enumerated()), id: \.offset) { n, t in Banner(text: t) { if model.messages.indices.contains(n) { model.messages.remove(at: n) } } }
                Group {
                    switch Section(rawValue: id) ?? .backup {
                    case .backup: BackupPage(model: model)
                    case .restore: RestorePage(model: model, browser: model.browser)
                    case .tests: TestsPage(model: model)
                    case .settings: SettingsPage(model: model)
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .sheet(item: $model.sheet) { s in
            Group {
                switch s {
                case .make: MakeSheet(model: model)
                case .open: OpenSheet(model: model)
                case .unlock(let id, let r): UnlockSheet(model: model, id: id, remember: r)
                case .code(let id): CodeSheet(model: model, id: id)
                case .password(let id): PasswordSheet(model: model, id: id)
                }
            }
            .environment(\.skin, skin)
        }
        .environment(\.skin, skin)
    }
}
/// Which backup the page is about, when there are several.
struct PlanPicker: View {
    @Bindable var model: BackupModel
    var body: some View {
        if model.plans.count > 1 {
            Picker("Backup", selection: Binding { model.plan?.id } set: { model.current = $0 }) { ForEach(model.plans) { p in Text(verbatim: "\(p.name) – \(p.repository.hexText.prefix(4))").tag(Optional(p.id)) } }
                .pickerStyle(.menu).labelsHidden().frame(maxWidth: 240)
        }
    }
}
/// Shown where a page needs a backup that is open.
struct NeedsBackup: View {
    let model: BackupModel, title: String, tagline: String, emblem: Emblem, features: [String]
    var body: some View {
        IntroPage(emblem, title: title, tagline: tagline, features: features) {
            if let p = model.plan { VStack(alignment: .leading, spacing: 30) { GoButton("Unlock") { model.sheet = .unlock(p.id) }; PlanPicker(model: model) }.padding(.top, 14) }
            else { GoButton("Set Up a Backup") { model.sheet = .make }.padding(.top, 14) }
        }
    }
}
