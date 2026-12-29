import BackupCore
import NovrinUI
import SwiftUI

struct SettingsPage: View {
    let model: BackupModel
    @State private var asks = false
    @State private var thins = false
    @State private var login: Bool?
    var body: some View {
        Scroll(title: "Settings") {
            if let p = model.plan {
                PlanPicker(model: model)
                settings(p)
            }
            Pane(title: "The app") {
                SettingLine(title: "Open when I log in", note: "Backups by schedule are made only while the app is open. It then starts without its window.") { toggle("Open when I log in", login ?? model.outside.isLoginItem()) { on in do { try model.outside.setLoginItem(on) } catch { model.say("macOS did not allow it: \(error.localizedDescription)") }; login = model.outside.isLoginItem() } }
                Note("The app keeps working when its window is closed. To stop it, quit it. It has no access to the internet and sends nothing anywhere; a server you connected in the Finder is used like a disk.")
                Note("Everything at the place of the backup is encrypted, file names too. The app’s own folder on this Mac holds the paths of your folders and of files with problems in plain text; only your account can open it.")
                Note("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")")
            }
        }
    }
    private func toggle(_ t: String, _ v: Bool, _ set: @escaping (Bool) -> Void) -> some View { Toggle(t, isOn: Binding { v } set: { set($0) }).toggleStyle(.switch).labelsHidden() }
    @ViewBuilder private func settings(_ p: Plan) -> some View {
        let id = p.id, isFree = model.jobs[id] == nil, isOpen = model.isOpen(p)
        Pane(title: "When") {
            SettingLine(title: "Make a backup", note: "While the app is open. A time that was missed is made up for.") { WhenPicker(when: Binding { p.when } set: { x in model.change(id) { $0.when = x } }) }
            SettingLine(title: "Warn when the last backup is older than") { Picker("Days", selection: Binding { p.oldDays } set: { x in model.change(id) { $0.oldDays = x } }) { ForEach([1, 3, 7, 14, 30, 90], id: \.self) { Text(verbatim: "\($0) \($0 == 1 ? "day" : "days")").tag($0) } }.labelsHidden().fixedSize() }
        }
        Pane(title: "Old states") {
            SettingLine(title: "Thin out old states", note: p.rule.words) { toggle("Thin out old states", p.rule.isOn) { x in model.change(id) { $0.rule.isOn = x } } }
            if p.rule.isOn {
                ForEach(Part.allCases, id: \.self) { part in
                    SettingLine(title: part.rawValue) { Picker(part.rawValue, selection: Binding { part.get(p.rule) } set: { x in model.change(id) { part.set(&$0.rule, x) } }) { ForEach(part.choices(p.rule), id: \.self) { Text(verbatim: part.words($0)).tag($0) } }.labelsHidden().fixedSize() }
                }
                SettingLine(title: "Thin out now", note: "Otherwise it is done once a day after a backup. Deleted states cannot be brought back.") { Button("Thin Out Now…") { thins = true }.modifier(PaneButton()).disabled(!isFree || !isOpen) }
            }
        }
        .alert("Thin out old states now?", isPresented: $thins) { Button("Thin Out", role: .destructive) { model.run(.thin, id) }; Button("Cancel", role: .cancel) {} } message: { Text(verbatim: p.rule.words + " All other states are deleted for good.") }
        Pane(title: "Left out") {
            Note("Folders inside the picked ones that are not backed up.")
            ForEach(p.leaveOut, id: \.self) { f in HStack { Text(verbatim: brief(f)).font(.system(size: 13.5)).lineLimit(1).truncationMode(.middle); Spacer(); Button("Back Up Again") { model.change(id) { $0.leaveOut.removeAll { $0 == f } } }.modifier(PaneButton()) } }
            Button("Leave Out a Folder…") { model.leaveOut(id) }.modifier(PaneButton()).disabled(p.folders.isEmpty)
        }
        Pane(title: "Tests") {
            SettingLine(title: "Test a sample after each backup", note: "Reads some of the saved files back and compares them.") { toggle("Test a sample after each backup", p.testsAfter) { x in model.change(id) { $0.testsAfter = x } } }
            SettingLine(title: "Test by schedule") { Picker("Test by schedule", selection: Binding { p.testEvery } set: { x in model.change(id) { $0.testEvery = x } }) { Text("Never").tag(Every.never); Text("Every day").tag(Every.day); Text("Every week").tag(Every.week); Text("Every month").tag(Every.month) }.labelsHidden().fixedSize() }
            if p.testEvery != .never { SettingLine(title: "Test everything by schedule", note: "Off: only a sample. On: the whole backup is read, which can take hours with a slow disk.") { toggle("Test everything by schedule", p.testsAll) { x in model.change(id) { $0.testsAll = x } } } }
            SettingLine(title: "Read every file again", note: "A backup looks at size and times to see what changed. This one reads everything again, in case something changed without a trace.") { Button("Back Up Thoroughly") { model.run(.backup, id, thorough: true); model.section = .backup }.modifier(PaneButton()).disabled(!isFree || !isOpen || p.folders.isEmpty) }
        }
        Pane(title: "Password") {
            SettingLine(title: "Keep the password in the Keychain", note: p.remembers ? "Programs that macOS lets into your Keychain could read it." : "Off: after each start of the app you type it once. Switching it on asks for the password.") { toggle("Keep the password in the Keychain", p.remembers) { x in if x { model.sheet = .unlock(id, remember: true) } else { model.forget(id) } } }
            SettingLine(title: "Change the password") { Button("Change…") { model.sheet = .password(id) }.modifier(PaneButton()).disabled(!isFree) }
            SettingLine(title: "New recovery sheet", note: "The old one stops working.") { Button("Recovery Sheet…") { model.sheet = .code(id) }.modifier(PaneButton()).disabled(!isFree || !isOpen) }
            if isOpen { SettingLine(title: "Lock now", note: "Until you type the password, no backup is made.") { Button("Lock") { model.lock(id) }.modifier(PaneButton()).disabled(!isFree) } }
        }
        Pane(title: "This backup") {
            Note(p.spot.path)
            SettingLine(title: "Take it out of the app", note: "The backup itself stays where it is and can be opened again.") { Button("Take Out…") { asks = true }.modifier(PaneButton()).disabled(!isFree) }
        }
        .alert("Take “\(p.name)” out of the app?", isPresented: $asks) { Button("Take Out", role: .destructive) { model.takeOut(id) }; Button("Cancel", role: .cancel) {} } message: { Text("No more backups are made to it. No file of the backup is deleted.") }
    }
    enum Part: String, CaseIterable {
        case hours = "Keep all states of the last", days = "Then the last one of each day for", weeks = "Then the last one of each week for", months = "Then the last one of each month for"
        func get(_ r: Rule) -> Int { switch self { case .hours: r.hours; case .days: r.days; case .weeks: r.weeks; case .months: r.months ?? -1 } }
        func set(_ r: inout Rule, _ x: Int) { switch self { case .hours: r.hours = x; case .days: r.days = x; case .weeks: r.weeks = x; case .months: r.months = x < 0 ? nil : x } }
        func choices(_ r: Rule) -> [Int] { Array(Set([get(r)] + { switch self { case .hours: [24, 48, 168]; case .days: [0, 7, 14, 30, 60, 90]; case .weeks: [0, 4, 12, 26, 52, 104]; case .months: [-1, 0, 6, 12, 24, 60] } }())).sorted { ($0 < 0 ? Int.max : $0) < ($1 < 0 ? Int.max : $1) } }
        func words(_ n: Int) -> String {
            switch self {
            case .hours: n % 24 == 0 && n > 24 ? "\(n / 24) days" : "\(n) hours"
            case .days: n == 0 ? "no day" : "\(n) days"
            case .weeks: n == 0 ? "no week" : "\(n) weeks"
            case .months: n < 0 ? "ever" : n == 0 ? "no month" : "\(n) months"
            }
        }
    }
}
