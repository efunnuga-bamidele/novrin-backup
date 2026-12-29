import AppKit
import BackupCore
import NovrinUI
import SwiftUI

let shortest = 10
/// Two fields for a new password, and what is wrong with it.
struct NewPassword: View {
    @Binding var one: String
    @Binding var two: String
    @State private var isPlain = false
    static func trouble(_ a: String, _ b: String) -> String? {
        if a.isEmpty { return "" }
        if a.count < shortest { return "At least \(shortest) characters. Four or five words that do not belong together are good and easy to remember." }
        if Set(a.lowercased()).count < 5 { return "Too simple." }
        if a != b { return b.isEmpty ? "" : "The two are not the same." }
        return nil
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) { SecretField(title: "New password", text: $one, isPlain: isPlain); SecretField(title: "Once more", text: $two, isPlain: isPlain) }
            HStack { Toggle("Show", isOn: $isPlain).toggleStyle(.checkbox); if let t = Self.trouble(one, two), !t.isEmpty { Note(t) } }
        }
    }
}
struct SheetButtons: View {
    let main: String, isReady: Bool, isBusy: Bool
    var cancel = "Cancel"
    let close: () -> Void, go: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            if isBusy { ProgressView().controlSize(.small); Note("This takes a moment on purpose: it makes guessing passwords slow.") }
            Spacer()
            Button(cancel, action: close).modifier(PaneButton()).keyboardShortcut(.cancelAction).disabled(isBusy)
            Button(main, action: go).buttonStyle(MainButton()).keyboardShortcut(.defaultAction).disabled(!isReady || isBusy)
        }
        .padding(.top, 4)
    }
}
struct WhenPicker: View {
    @Binding var when: When
    enum Kind: String, CaseIterable { case byHand = "Only by hand", hourly = "Every hour", daily = "Every day", weekly = "Every week", connected = "When the disk is connected" }
    private var kind: Kind { switch when { case .byHand: .byHand; case .hourly: .hourly; case .daily: .daily; case .weekly: .weekly; case .connected: .connected } }
    private var time: Date { let (h, m) = { switch when { case .daily(let h, let m), .weekly(_, let h, let m): (h, m); default: (20, 0) } }(); return Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: .now) ?? .now }
    private func set(_ k: Kind) { let c = Calendar.current.dateComponents([.hour, .minute], from: time), (h, m) = (c.hour ?? 20, c.minute ?? 0); when = switch k { case .byHand: .byHand; case .hourly: .hourly; case .daily: .daily(hour: h, minute: m); case .weekly: .weekly(day: 1, hour: h, minute: m); case .connected: .connected } }
    var body: some View {
        HStack(spacing: 8) {
            Picker("How often", selection: Binding { kind } set: { set($0) }) { ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
            if case .weekly(let d, let h, let m) = when { Picker("Day", selection: Binding { d } set: { when = .weekly(day: $0, hour: h, minute: m) }) { ForEach(1...7, id: \.self) { Text(verbatim: Calendar.current.weekdaySymbols[$0 - 1]).tag($0) } }.labelsHidden().fixedSize() }
            if kind == .daily || kind == .weekly {
                DatePicker("Time", selection: Binding { time } set: { let c = Calendar.current.dateComponents([.hour, .minute], from: $0); if case .weekly(let d, _, _) = when { when = .weekly(day: d, hour: c.hour ?? 20, minute: c.minute ?? 0) } else { when = .daily(hour: c.hour ?? 20, minute: c.minute ?? 0) } }, displayedComponents: .hourAndMinute).labelsHidden().fixedSize()
            }
        }
    }
}

struct MakeSheet: View {
    let model: BackupModel
    @State var folders: [String] = []
    @State var place: String?
    @State private var one = ""
    @State private var two = ""
    @State private var remember = false
    @State private var wantsSheet = true
    @State private var knows = false
    @State private var when = When.daily(hour: 20, minute: 0)
    @State private var trouble: String?
    @Environment(\.skin) private var skin
    static func placeWords(_ p: String, _ folders: [String]) -> (String, Bool)? {
        func disk(_ x: String) -> Int32? { var s = stat(); return stat(x, &s) == 0 ? s.st_dev : nil }
        if folders.contains(where: { p == $0 || p.hasPrefix($0 == "/" ? "/" : $0 + "/") }) { return ("This place is inside a folder that is backed up. When that folder is lost, the backup is lost with it. Pick another disk if you can.", true) }
        if let d = disk(p), folders.contains(where: { disk($0) == d }) { return ("This is the same disk as your files. It helps against deleting by mistake, not when the disk breaks or the Mac is stolen.", true) }
        return nil
    }
    private var isReady: Bool { !folders.isEmpty && place != nil && NewPassword.trouble(one, two) == nil && knows }
    var body: some View {
        SheetBox(title: "Set up a backup", width: 640) {
            VStack(alignment: .leading, spacing: 6) {
                HStack { Text("What").font(.system(size: 14, weight: .semibold)); Note("Folders with everything in them. They are only read."); Spacer(); Button("Add Folders…") { model.add(model.outside.pickFolders("Pick folders to back up. They are only read.", "Add", true), to: &folders, place: nil) }.modifier(PaneButton()) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) { ForEach(folders, id: \.self) { f in HStack { Text(verbatim: brief(f)).font(.system(size: 13)).lineLimit(1).truncationMode(.middle); Spacer(); Button("Remove") { folders.removeAll { $0 == f } }.modifier(PaneButton()).accessibilityLabel("Remove \((f as NSString).lastPathComponent)") } } }
                }
                .frame(height: min(108, Double(folders.count) * 36))
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack { Text("Where").font(.system(size: 14, weight: .semibold)); Note(place.map(brief) ?? "Best on another disk or a connected server."); Spacer(); Button("Pick a Place…") { if let u = model.outside.pickFolders("Pick where the backup goes. A folder “Novrin Backup” is made there.", "Pick", false).first { place = realPath(u.path) ?? u.path } }.modifier(PaneButton()) }
                if let place { Note("A new folder “Novrin Backup” is made there. Nothing else is touched."); if let (t, bad) = Self.placeWords(place, folders) { Hint(text: t, isBad: bad) } }
            }
            HStack { Text("When").font(.system(size: 14, weight: .semibold)); WhenPicker(when: $when); Note("while the app is open"); Spacer() }
            VStack(alignment: .leading, spacing: 8) {
                Text("Password").font(.system(size: 14, weight: .semibold))
                NewPassword(one: $one, two: $two)
                Hint(text: "Without this password nobody can open the backup: not you, not us, nobody. It cannot be reset. Only a recovery sheet can open it too.")
                Toggle("I have understood this", isOn: $knows).toggleStyle(.checkbox)
                Toggle("Make a recovery sheet to print or save next", isOn: $wantsSheet).toggleStyle(.checkbox)
                Toggle("Keep the password in this Mac’s Keychain, so that backups can start without asking", isOn: $remember).toggleStyle(.checkbox)
            }
            if let trouble { Hint(text: trouble) }
            SheetButtons(main: "Make the Backup", isReady: isReady, isBusy: model.isBusy) { model.sheet = nil } go: {
                guard let place else { return }
                Task {
                    trouble = await model.make(folders: folders, place: place, password: one, remember: remember, when: when)
                    guard trouble == nil, let id = model.current else { return }
                    (one, two) = ("", "")
                    model.section = .backup
                    model.sheet = wantsSheet ? .code(id) : nil
                    if !wantsSheet { model.run(.backup, id) }
                }
            }
        }
    }
}
/// Password or code, for opening and unlocking.
private struct SecretEntry: View {
    @Binding var word: String
    @Binding var isCode: Bool
    var body: some View {
        Picker("Open with", selection: $isCode) { Text("Password").tag(false); Text("Recovery code").tag(true) }.pickerStyle(.segmented).labelsHidden().fixedSize()
        SecretField(title: isCode ? "Code from the recovery sheet" : "Password", text: $word, isPlain: isCode)
    }
}
struct OpenSheet: View {
    let model: BackupModel
    @State var place: String?
    @State private var word = ""
    @State private var isCode = false
    @State private var remember = false
    @State private var trouble: String?
    var body: some View {
        SheetBox(title: "Open an existing backup") {
            Note("For a backup that was made before, also on another Mac. Pick its folder: the one with “keys”, “packs” and “states” in it.")
            HStack { Text(verbatim: place.map(brief) ?? "No folder picked").font(.system(size: 13.5)).lineLimit(1).truncationMode(.middle); Spacer(); Button("Pick the Folder…") { if let u = model.outside.pickFolders("Pick the folder of the backup.", "Pick", false).first { place = u.path } }.modifier(PaneButton()) }
            SecretEntry(word: $word, isCode: $isCode)
            if !isCode { Toggle("Keep the password in this Mac’s Keychain", isOn: $remember).toggleStyle(.checkbox) }
            Note("Old states stay until you switch on “Thin out old states” under Settings.")
            if let trouble { Hint(text: trouble) }
            SheetButtons(main: "Open", isReady: place != nil && !word.isEmpty, isBusy: model.isBusy) { model.sheet = nil } go: {
                guard let place else { return }
                Task {
                    trouble = await model.openExisting(place, isCode ? .code(word) : .password(word), remember: remember && !isCode)
                    if trouble == nil { word = ""; model.sheet = nil; model.section = .restore }
                }
            }
        }
    }
}
struct UnlockSheet: View {
    let model: BackupModel, id: UUID
    @State private var word = ""
    @State private var isCode = false
    @State var remember = false
    @State private var trouble: String?
    var body: some View {
        SheetBox(title: "Unlock “\(model.plan(id)?.name ?? "")”") {
            SecretEntry(word: $word, isCode: $isCode)
            if !isCode { Toggle("Keep the password in this Mac’s Keychain", isOn: $remember).toggleStyle(.checkbox) }
            Note(isCode ? "Forgot the password? Afterwards you can choose a new one under Settings." : "The app forgets the password when it quits, unless you keep it in the Keychain.")
            if let trouble { Hint(text: trouble) }
            SheetButtons(main: "Unlock", isReady: !word.isEmpty, isBusy: model.isBusy) { model.sheet = nil } go: {
                Task { trouble = await model.unlock(id, isCode ? .code(word) : .password(word), remember: remember && !isCode); if trouble == nil { word = ""; model.sheet = nil } }
            }
        }
    }
}
struct CodeSheet: View {
    let model: BackupModel, id: UUID
    @State private var code: String?
    @State private var trouble: String?
    @State private var isKept = false
    @Environment(\.skin) private var skin
    private func close() {
        code = nil
        model.sheet = nil
        if let p = model.plan(id), p.lastState == nil, !p.folders.isEmpty { model.run(.backup, id) }
    }
    private var page: NSAttributedString? { code.map { c in RecoverySheet.text(c, name: model.plan(id)?.name ?? "", place: model.plan(id)?.spot.path ?? "", made: .now) } }
    var body: some View {
        SheetBox(title: "Recovery sheet") {
            if let code {
                Text(verbatim: code).font(.system(size: 17, weight: .medium, design: .monospaced)).textSelection(.enabled).padding(12).frame(maxWidth: .infinity, alignment: .leading).background(skin.faint, in: .rect(cornerRadius: 8))
                Hint(text: "Whoever has this code can open the backup. The app shows it only now and does not keep it.")
                HStack {
                    Button("Print…") { if let page { if RecoverySheet.print(page) { isKept = true } } }.modifier(PaneButton())
                    Button("Save as PDF…") { if let page, let u = model.outside.pickFile("Recovery sheet.pdf") { do { try RecoverySheet.save(page, to: u); isKept = true } catch { trouble = error.localizedDescription } } }.modifier(PaneButton())
                    Spacer()
                }
                Toggle("I have printed, saved or written down the code", isOn: $isKept).toggleStyle(.checkbox)
            } else {
                Note("A page with a code that opens the backup when the password is forgotten. Print it and keep it in a safe place, not beside the disk. An older sheet of this backup stops working when you press “Done”.")
            }
            if let trouble { Hint(text: trouble) }
            HStack(spacing: 10) {
                if model.isBusy { ProgressView().controlSize(.small) }
                Spacer()
                if code == nil {
                    Button("Not Now", action: close).modifier(PaneButton()).keyboardShortcut(.cancelAction).disabled(model.isBusy)
                    Button("Make the Sheet") { Task { switch await model.makeCode(id) { case .success(let c): (code, trouble) = (c, nil); case .failure(let e): trouble = e.localizedDescription } } }.buttonStyle(MainButton()).keyboardShortcut(.defaultAction).disabled(model.isBusy)
                } else { Button("Done") { Task { if let code { await model.confirmCode(id, code) }; close() } }.buttonStyle(MainButton()).keyboardShortcut(.defaultAction).disabled(!isKept || model.isBusy) }
            }
        }
        .interactiveDismissDisabled(code != nil && !isKept)
    }
}
struct PasswordSheet: View {
    let model: BackupModel, id: UUID
    @State private var word = ""
    @State private var isCode = false
    @State private var one = ""
    @State private var two = ""
    @State private var trouble: String?
    var body: some View {
        SheetBox(title: "Choose a new password") {
            Note("First the old password, or the code of the recovery sheet.")
            SecretEntry(word: $word, isCode: $isCode)
            NewPassword(one: $one, two: $two)
            Note("The recovery sheet stays as it is. Someone who copied the backup earlier and knows the old password can still open that copy.")
            if let trouble { Hint(text: trouble) }
            SheetButtons(main: "Change", isReady: !word.isEmpty && NewPassword.trouble(one, two) == nil, isBusy: model.isBusy) { model.sheet = nil } go: {
                Task { trouble = await model.changePassword(id, from: isCode ? .code(word) : .password(word), to: one); if trouble == nil { (word, one, two) = ("", "", ""); model.sheet = nil } }
            }
        }
    }
}
