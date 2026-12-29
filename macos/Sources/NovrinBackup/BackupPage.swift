import BackupCore
import NovrinUI
import SwiftUI

struct BackupPage: View {
    let model: BackupModel
    var body: some View {
        if model.plans.isEmpty {
            IntroPage(.app, title: "Novrin Backup", tagline: "Encrypted copies of the folders you pick, and proof that they can be brought back.", features: ["Your files are only read, never changed", "Nobody can open the backup without your password", "Files are read back and compared"]) {
                VStack(alignment: .leading, spacing: 30) {
                    GoButton("Set Up a Backup") { model.sheet = .make }
                    Button("Open an Existing Backup…") { model.sheet = .open }.buttonStyle(.chip)
                }
                .padding(.top, 14)
            }
        } else {
            Scroll(title: "Backup") {
                ForEach(model.plans) { p in PlanPane(model: model, plan: p) }
                HStack { Button("Add Another Backup…") { model.sheet = .make }.buttonStyle(.chip); Button("Open an Existing Backup…") { model.sheet = .open }.buttonStyle(.chip); Spacer() }
                Note("One backup is not enough. Keep a second one on another disk or in another place. This app saves the folders you pick; it does not replace Time Machine and cannot set up a whole Mac again.").environment(\.skin, .dark).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
struct JobLine: View {
    let model: BackupModel, id: UUID, job: BackupModel.Job
    @Environment(\.skin) private var skin
    private var words: String {
        let p = job.progress
        if job.isStopping { return "Stopping…" }
        var s = p.bytes.size + " read"
        if let of = p.ofBytes, of > 0 { s = "\(p.bytes.size) of \(job.kind == .backup ? "about " : "")\(of.size)" }
        if job.kind == .backup { s += " · \(p.files.formatted()) files · \(p.added.size) new" }
        return s
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(verbatim: job.title + "…").font(.system(size: 14, weight: .medium)); Spacer(); Button("Stop") { model.stop(id) }.modifier(PaneButton()).disabled(job.isStopping) }
            if let of = job.progress.ofBytes, of > 0 { ProgressView(value: min(1, Double(job.progress.bytes) / Double(of))).accessibilityLabel(job.title) } else { ProgressView().progressViewStyle(.linear).accessibilityLabel(job.title) }
            Text(verbatim: words).font(.system(size: 12.5).monospacedDigit()).foregroundStyle(skin.soft)
            Text(verbatim: job.progress.at.isEmpty ? " " : brief(job.progress.at)).font(.system(size: 12)).foregroundStyle(skin.soft).lineLimit(1).truncationMode(.middle)
        }
    }
}
private struct PlanPane: View {
    let model: BackupModel, plan: Plan
    @State private var isOpen = false
    @Environment(\.skin) private var skin
    private var next: String {
        if plan.folders.isEmpty { return "No folder is picked. The backup is only here to bring files back." }
        switch plan.when {
        case .byHand: return "Backups are made only when you press the button."
        case .connected: return "The next backup starts when the disk is connected."
        default:
            guard model.isOpen(plan), let d = plan.when.next(after: plan.lastState) else { return "" }
            return d <= .now ? "A backup is due, and starts by itself when the place is there." : "Next backup: \(d.words), while the app is open."
        }
    }
    var body: some View {
        let job = model.jobs[plan.id], warnings = model.warnings(plan)
        Pane {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: plan.name).font(.system(size: 18, weight: .medium)).accessibilityAddTraits(.isHeader)
                    Note(brief(plan.spot.path))
                }
                Spacer(minLength: 8)
                if job == nil {
                    if model.isOpen(plan) {
                        Button("Back Up Now") { model.run(.backup, plan.id) }.buttonStyle(MainButton()).disabled(plan.folders.isEmpty)
                    } else { Button("Unlock…") { model.sheet = .unlock(plan.id) }.buttonStyle(MainButton()) }
                }
            }
            if let job { JobLine(model: model, id: plan.id, job: job) }
            if let last = plan.lastState {
                HStack(alignment: .top, spacing: 34) {
                    fact("Last backup", last.words.start)
                    fact("In it", "\(plan.lastFiles.formatted()) files, \(plan.lastBytes.size)")
                    fact("States", plan.states.count.formatted())
                    if plan.size > 0 { fact("Takes up", plan.size.size) }
                }
                .padding(.vertical, 2)
            }
            ForEach(warnings) { w in Hint(text: w.text, isBad: w.isBad) }
            if !plan.lost.isEmpty { Button("I Know About the Missing States") { model.change(plan.id) { ($0.lost, $0.thinTrouble, $0.lastThin) = ([], nil, nil) } }.modifier(PaneButton()).disabled(job != nil) }
            if let t = plan.tests.first {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: t.saysLittle ? "circle.dashed" : t.isGood ? "checkmark.seal" : "exclamationmark.triangle.fill").foregroundStyle(t.isGood ? skin.good : skin.alarm).accessibilityHidden(true)
                    Note("Last test, \(t.date.words): \(t.words)")
                }
            }
            if !next.isEmpty, job == nil { Note(next) }
            Divider().overlay(skin.faint)
            Text("Folders").font(.system(size: 13, weight: .medium)).foregroundStyle(skin.soft)
            ForEach(plan.folders, id: \.self) { f in
                HStack(spacing: 10) {
                    Image(systemName: "folder").foregroundStyle(skin.soft).accessibilityHidden(true)
                    Text(verbatim: brief(f)).font(.system(size: 13.5)).lineLimit(1).truncationMode(.middle).help(f)
                    Spacer(minLength: 8)
                    Button("Remove") { model.remove(f, plan.id) }.modifier(PaneButton()).disabled(job != nil).accessibilityLabel("Remove \((f as NSString).lastPathComponent)")
                }
            }
            HStack { Button("Add Folder…") { model.addFolders(plan.id) }.modifier(PaneButton()).disabled(job != nil); if !plan.leaveOut.isEmpty { Note("\(plan.leaveOut.count) left out, see Settings") }; Spacer() }
            if !plan.notes.isEmpty {
                DisclosureGroup(isExpanded: $isOpen) { Omissions(plan: plan) } label: { Text(verbatim: "Not saved, or not well (\(plan.noteCount.formatted()))").font(.system(size: 13, weight: .medium)) }
            }
        }
    }
    private func fact(_ t: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) { Text(verbatim: t).font(.system(size: 12)).foregroundStyle(skin.soft); Text(verbatim: v).font(.system(size: 14, weight: .medium)) }.accessibilityElement(children: .combine)
    }
}
private struct Omissions: View {
    let plan: Plan
    var body: some View {
        let groups = Dictionary(grouping: plan.notes, by: \.reason)
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(Omission.Reason.allCases.filter { groups[$0] != nil }, id: \.self) { r in
                Text(verbatim: r.title).font(.system(size: 12.5, weight: .semibold)).padding(.top, 6)
                if r == .notAllowed { Note("If you want them saved, you can allow the app to read them in System Settings under Privacy & Security. The app does not ask for it by itself.") }
                ForEach(groups[r]!.prefix(200)) { n in Note(brief(n.path) + (n.words.isEmpty ? "" : " – \(n.words)")) }
                if groups[r]!.count > 200 { Note("and \((groups[r]!.count - 200).formatted()) more") }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
