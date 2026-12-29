import BackupCore
import NovrinUI
import SwiftUI

struct RestorePage: View {
    let model: BackupModel
    @Bindable var browser: Browser
    @Environment(\.skin) private var skin
    var body: some View {
        if let p = model.plan, model.isOpen(p) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) { PageHead("Restore"); PlanPicker(model: model) }
                if let t = browser.trouble { Banner(text: t).padding(.horizontal, -24) }
                if let r = browser.result { ResultPane(model: model, browser: browser, result: r) }
                if browser.states.isEmpty {
                    Pane { Note(browser.isLoading ? "Opening the backup…" : browser.trouble == nil ? "There is no state in this backup yet." : "The backup cannot be looked at now."); Button("Try Again") { browser.refresh() }.modifier(PaneButton()).disabled(browser.isLoading) }
                    Spacer()
                } else {
                    HStack(alignment: .top, spacing: 12) { dates.frame(width: 210); files }
                }
                if browser.isRestoring {
                    Pane { HStack(spacing: 12) { ProgressView().controlSize(.small); Text(verbatim: "Bringing back: \(browser.progress.files.formatted()) files, \(browser.progress.bytes.size)").font(.system(size: 13).monospacedDigit()); Spacer(); Button("Stop") { browser.stop.pull() }.modifier(PaneButton()) } }
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 16)
            .onAppear { if browser.states.isEmpty { browser.refresh() } }
            .sheet(item: $browser.look, onDismiss: { browser.endLook() }) { l in LookSheet(look: l) { browser.look = nil }.environment(\.skin, skin) }
            .sheet(item: $browser.ask) { a in AskSheet(browser: browser, ask: a).environment(\.skin, skin) }
        } else {
            NeedsBackup(model: model, title: "Restore", tagline: "Bring back one file or everything, from any date.", emblem: .restore, features: ["Browse by date, or search by name", "Look at a file before you bring it back", "Nothing is replaced without asking"])
        }
    }
    private var dates: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Dates").font(.system(size: 13, weight: .medium)).foregroundStyle(skin.soft).padding(14).accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(browser.states) { s in
                        Button { browser.state = s.name } label: {
                            VStack(alignment: .leading, spacing: 1) { Text(verbatim: s.started.words.start).font(.system(size: 13, weight: .medium)); Text(verbatim: "\(s.files.formatted()) files, \(s.bytes.size)").font(.system(size: 11.5)).foregroundStyle(skin.soft) }
                                .padding(.horizontal, 10).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                                .background(browser.state == s.name ? skin.accent(.teal).opacity(0.22) : .clear, in: .rect(cornerRadius: 8)).contentShape(.rect)
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(browser.state == s.name ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top).modifier(PaneBack())
    }
    private var files: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(skin.soft).accessibilityHidden(true)
                TextField("Search by name", text: $browser.question).textFieldStyle(.plain).font(.system(size: 14))
                if !browser.question.isEmpty { Button { browser.question = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(skin.soft).accessibilityLabel("Clear the search") }
                Toggle("In all dates", isOn: $browser.inAll).toggleStyle(.checkbox)
            }
            .padding(.horizontal, 10).frame(height: 34).background(skin.faint, in: .rect(cornerRadius: 8))
            if browser.hits == nil { path }
            list
            HStack(spacing: 10) {
                Button("Look at It") { if let s = one { browser.show(s) } }.modifier(PaneButton()).disabled(one?.entry.kind != .file).keyboardShortcut("y")
                if browser.isLoading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Bring Back All…") { browser.bringBack(all: true) }.modifier(PaneButton()).disabled(browser.isRestoring)
                Button(browser.picked.count > 1 ? "Bring Back \(browser.picked.count)…" : "Bring Back…") { browser.bringBack(all: false) }.buttonStyle(MainButton()).disabled(browser.picked.isEmpty || browser.isRestoring)
            }
        }
        .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).modifier(PaneBack())
    }
    private var one: Browser.Step? {
        guard browser.picked.count == 1, let id = browser.picked.first else { return nil }
        if let h = browser.hits { return h.first { $0.id == id }.map { .init(entry: $0.entry, path: $0.path) } }
        return browser.rows.first { $0.path == id }
    }
    private var path: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                Button("All folders") { browser.up(to: 0) }.buttonStyle(.plain).disabled(browser.steps.isEmpty)
                ForEach(Array(browser.steps.enumerated()), id: \.offset) { n, s in
                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(skin.soft).accessibilityHidden(true)
                    Button(s.entry.title.isEmpty ? s.path : s.entry.title) { browser.up(to: n + 1) }.buttonStyle(.plain)
                }
            }
            .font(.system(size: 13, weight: .medium))
        }
        .frame(height: 20)
    }
    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                if let hits = browser.hits {
                    ForEach(hits) { h in Row(browser: browser, id: h.id, step: .init(entry: h.entry, path: h.path), under: brief((h.path as NSString).deletingLastPathComponent) + (browser.inAll ? " · \(h.date.words)" : "")) }
                    if hits.isEmpty, !browser.isLoading { Note("No name in \(browser.inAll ? "any state" : "this state") holds “\(browser.question)”.").padding(10) }
                    if let n = browser.hitNote, !n.isEmpty { Note(n).padding(10) }
                } else {
                    ForEach(browser.rows, id: \.path) { r in Row(browser: browser, id: r.path, step: r, under: browser.steps.isEmpty ? brief((r.path as NSString).deletingLastPathComponent) : nil) }
                    if browser.rows.isEmpty, !browser.isLoading { Note("Nothing in it.").padding(10) }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }
}
private struct Row: View {
    let browser: Browser, id: String, step: Browser.Step, under: String?
    @Environment(\.skin) private var skin
    private var isPicked: Bool { browser.picked.contains(id) }
    private var icon: String { switch step.entry.kind { case .folder: "folder.fill"; case .link: "arrowshape.turn.up.right"; case .file: "doc" } }
    private func pick() { if isPicked { browser.picked.remove(id) } else { browser.picked.insert(id) } }
    var body: some View {
        HStack(spacing: 10) {
            Toggle("Pick \(step.entry.title)", isOn: Binding { isPicked } set: { _ in pick() }).toggleStyle(.checkbox).labelsHidden()
            Button { if step.entry.kind == .folder, browser.hits == nil { browser.enter(step.path) } else { pick() } } label: {
                HStack(spacing: 10) {
                    Image(systemName: icon).foregroundStyle(step.entry.kind == .folder ? skin.accent(.teal) : skin.soft).frame(width: 18).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: step.entry.title.isEmpty ? step.path : step.entry.title).font(.system(size: 13.5)).lineLimit(1).truncationMode(.middle)
                        if let under { Text(verbatim: under).font(.system(size: 11.5)).foregroundStyle(skin.soft).lineLimit(1).truncationMode(.middle) }
                        if step.entry.marks.contains(.mixed) { Text("Changed while it was read; may be a mixture").font(.system(size: 11.5)).foregroundStyle(skin.alarm) }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                    if step.entry.kind == .file { Text(verbatim: step.entry.size.size).font(.system(size: 12).monospacedDigit()).foregroundStyle(skin.soft).fixedSize() }
                    Text(verbatim: step.entry.changed.date.formatted(date: .abbreviated, time: .omitted)).font(.system(size: 12).monospacedDigit()).foregroundStyle(skin.soft).frame(width: 96, alignment: .trailing)
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(skin.soft).opacity(step.entry.kind == .folder && browser.hits == nil ? 1 : 0).accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityHint(step.entry.kind == .folder && browser.hits == nil ? "Opens the folder" : "Picks it")
        }
        .padding(.horizontal, 8).frame(minHeight: under == nil ? 30 : 38).background(isPicked ? skin.accent(.teal).opacity(0.2) : .clear, in: .rect(cornerRadius: 7))
    }
}
private struct ResultPane: View {
    let model: BackupModel, browser: Browser, result: Restore.Result
    @State private var isOpen = false
    @Environment(\.skin) private var skin
    var body: some View {
        let list = result.failed + result.partly
        Pane {
            HStack(alignment: .top, spacing: 12) {
                Hint(text: result.words, isBad: !result.isWhole)
                Spacer(minLength: 8)
                if let f = browser.resultFolder { Button("Show in Finder") { model.outside.show([URL(fileURLWithPath: f)]) }.modifier(PaneButton()) }
                Button("Close") { browser.result = nil }.modifier(PaneButton())
            }
            if !list.isEmpty || !result.renamed.isEmpty {
                DisclosureGroup("Details", isExpanded: $isOpen) {
                    ScrollView { LazyVStack(alignment: .leading, spacing: 4) { ForEach(Array(list.enumerated()), id: \.offset) { Note("\(brief($1.path)): \($1.words)") }; ForEach(result.renamed, id: \.self) { Note("New name: \($0)") } }.frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 110)
                }
                .font(.system(size: 13, weight: .medium))
            }
        }
    }
}
private struct AskSheet: View {
    let browser: Browser, ask: Browser.Ask
    private var files: Bool { ask.taken.contains { $0.isFile } }
    private func go(_ c: Restore.Clash) { browser.ask = nil; browser.bring(ask.items, ask.target, c) }
    var body: some View {
        SheetBox(title: ask.taken.count == 1 ? "“\(ask.taken[0].name)” is there already" : "\(ask.taken.count) names are taken") {
            if ask.taken.count > 1 { Note(ask.taken.prefix(8).map(\.name).joined(separator: ", ") + (ask.taken.count > 8 ? " …" : "")) }
            Note("In “\((ask.target as NSString).lastPathComponent)”. What should happen?")
            VStack(alignment: .leading, spacing: 8) {
                line("Keep Both", "What comes from the backup gets a new name.", .keepBoth)
                line("Leave Out", "What is there stays, and is not brought back.", .leave)
                if files { line("Replace Files", "Files that are there go to the Trash. A folder is never replaced; it gets a new name.", .replace) }
            }
            HStack { Spacer(); Button("Cancel") { browser.ask = nil }.modifier(PaneButton()).keyboardShortcut(.cancelAction) }
        }
    }
    private func line(_ t: String, _ n: String, _ c: Restore.Clash) -> some View { HStack(spacing: 12) { Button(t) { go(c) }.modifier(PaneButton()).frame(width: 130, alignment: .leading); Note(n) } }
}
