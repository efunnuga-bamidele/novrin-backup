import BackupCore
import NovrinUI
import SwiftUI

struct TestsPage: View {
    let model: BackupModel
    @Environment(\.skin) private var skin
    var body: some View {
        if let p = model.plan, model.isOpen(p) {
            Scroll(title: "Tests", note: "What is named here was really read back from the backup, decrypted and compared. Nothing else was checked.") {
                PlanPicker(model: model)
                Pane {
                    if let job = model.jobs[p.id] { JobLine(model: model, id: p.id, job: job) } else {
                        SettingLine(title: "Test a sample", note: "Reads some files back and compares them with the files on this Mac.") { Button("Test a Sample") { model.run(.sample, p.id) }.buttonStyle(MainButton()).disabled(p.states.isEmpty) }
                        SettingLine(title: "Test everything", note: "Reads every state and all of its data back. That takes about as long as copying \(p.size > 0 ? p.size.size : "the backup") from the disk.") { Button("Test Everything") { model.run(.everything, p.id) }.modifier(PaneButton()).disabled(p.states.isEmpty) }
                    }
                }
                if p.affectedCount > 0 {
                    Pane(title: "Cannot be brought back whole (\(p.affectedCount.formatted()))") {
                        Note("Files that are still on this Mac are saved again by the next backup. Older versions of them may stay damaged. Damage often means that the disk is failing: make a second backup on another one.")
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(p.affected.prefix(300)) { a in VStack(alignment: .leading, spacing: 1) { Text(verbatim: brief(a.path)).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true); Note("In \(a.states.count == 1 ? "the state of \(a.states[0].words)" : "\(a.states.count) states, the newest of \((a.states.max() ?? .now).words)")") } }
                            if p.affectedCount > min(300, p.affected.count) { Note("and \((p.affectedCount - min(300, p.affected.count)).formatted()) more") }
                        }
                    }
                }
                Pane(title: "What was tested") {
                    if p.tests.isEmpty { Note("Nothing was tested yet.") } else if p.lastFull == nil { Hint(text: "Everything was never tested yet, only samples.", isBad: false) }
                    ForEach(Array(p.tests.prefix(30).enumerated()), id: \.offset) { _, t in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: t.isGood ? (t.saysLittle ? "circle.dashed" : "checkmark.seal") : "exclamationmark.triangle.fill").foregroundStyle(t.isGood ? skin.good : skin.alarm).accessibilityLabel(t.saysLittle ? "Little or nothing was read" : t.isGood ? "No damage found" : "Damage found")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "\(t.kind == .sample ? "Sample" : "Everything"), \(t.date.words)").font(.system(size: 13.5, weight: .medium))
                                Note(t.words)
                                if !t.different.isEmpty { Note("Not the same as on this Mac: " + t.different.prefix(10).map(brief).joined(separator: ", ")) }
                            }
                        }
                    }
                }
            }
        } else {
            NeedsBackup(model: model, title: "Tests", tagline: "A backup is worth only what comes back out of it.", emblem: .tests, features: ["Files are read back and compared", "A sample after every backup, or everything", "Damage is named, file by file"])
        }
    }
}
