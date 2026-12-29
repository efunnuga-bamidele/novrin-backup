import BackupCore
import SwiftUI

/// Looks around in the states of the current backup and brings files back.
@MainActor @Observable final class Browser {
    /// One opened backup, used by one thread at a time.
    final class Shelf: @unchecked Sendable {
        private let turn = NSLock()
        private let repo: Repository
        init(_ r: Repository) { repo = r }
        func use<T>(_ body: (Repository) throws -> T) rethrows -> T { turn.lock(); defer { turn.unlock() }; return try body(repo) }
    }
    struct Step: Equatable { var entry: Entry, path: String }

    @ObservationIgnored private unowned let model: BackupModel
    @ObservationIgnored private var shelf: Shelf?
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var asked = 0
    private(set) var states: [Snapshot] = []
    private(set) var isLoading = false
    var trouble: String?
    var state: String? { didSet { if state != oldValue { steps = []; load() } } }
    /// The way down to the folder that is shown; empty shows the picked folders.
    private(set) var steps: [Step] = []
    private(set) var rows: [Step] = []
    var picked: Set<String> = []
    var question = "" { didSet { if question != oldValue { search() } } }
    var inAll = false { didSet { if inAll != oldValue { search() } } }
    private(set) var hits: [Browse.Hit]?
    private(set) var hitNote: String?
    // Bringing back
    private(set) var isRestoring = false
    private(set) var progress = Progress()
    @ObservationIgnored private(set) var stop = Stop()
    /// Stays until the user closes it: it names what was not brought back.
    var result: Restore.Result?
    var resultFolder: String?
    /// Names that are taken; the user is asked what to do.
    struct Ask: Identifiable { let id = UUID(); var items: [Restore.Item], target: String, taken: [(name: String, isFile: Bool)] }
    var ask: Ask?
    var look: Look?

    init(_ m: BackupModel) { model = m }

    func reset() { turn += 1; asked += 1; (shelf, states, rows, hits, trouble, look) = (nil, [], [], nil, nil, nil); steps = []; picked = []; question = ""; isLoading = false; state = nil }
    /// Something was written, or another backup is looked at.
    func changed() { if model.section == .restore { refresh() } else { reset() } }
    /// Opens the backup, or looks again after something was written.
    func refresh() {
        guard let p = model.plan, let open = model.opener(p) else { return }
        turn += 1
        let t = turn
        let wasLoading = isLoading
        isLoading = true
        Task {
            do {
                let (s, all) = try await apart { let r = try open(); return (Shelf(r), r.states) }
                guard t == turn else { return }
                (shelf, states, trouble, isLoading) = (s, all, nil, false)
                if let state, all.contains(where: { $0.name == state }) { if wasLoading { load() } } else { state = all.first?.name; if all.isEmpty { rows = [] } }
            } catch { if t == turn { (trouble, isLoading, rows, states) = (error.localizedDescription, false, [], []) } }
        }
    }
    var snapshot: Snapshot? { states.first { $0.name == state } }
    private func load() {
        picked = []
        guard let s = snapshot, let shelf else { return }
        if hits != nil { hits = []; search() }
        turn += 1
        guard let last = steps.last else { isLoading = false; rows = s.folders.map { Step(entry: $0.entry, path: $0.path) }; return }
        // Nothing of the folder or date before can be picked meanwhile
        rows = []
        let t = turn
        isLoading = true
        Task {
            do {
                let l = try await apart { try shelf.use { try Browse.list($0, last.entry) } }
                guard t == turn else { return }
                rows = l.map { Step(entry: $0, path: last.path + "/" + $0.title) }
                (trouble, isLoading) = (nil, false)
            } catch { if t == turn { (rows, trouble, isLoading) = ([], error.localizedDescription, false) } }
        }
    }
    /// By path, out of the list as it is now: a row on the screen may still be the one of the date before.
    func enter(_ path: String) { if hits == nil, let s = rows.first(where: { $0.path == path }), s.entry.kind == .folder { steps.append(s); load() } }
    func up(to n: Int) { steps = Array(steps.prefix(n)); load() }

    private func search() {
        picked = []
        guard !question.trimmingCharacters(in: .whitespaces).isEmpty, let shelf else { asked += 1; if hits != nil { isLoading = false }; (hits, hitNote) = (nil, nil); return }
        asked += 1
        isLoading = true
        let t = asked, q = question, all = inAll ? states : snapshot.map { [$0] } ?? []
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard t == asked else { return }
            do {
                let r = try await apart { try shelf.use { try Browse.search($0, q, in: all) } }
                guard t == asked else { return }
                (hits, isLoading, trouble) = (r.hits, false, nil)
                hitNote = [r.hasMore ? "Only the first \(r.hits.count) are shown." : "", r.unread > 0 ? "\(r.unread) damaged folders could not be searched." : ""].filter { !$0.isEmpty }.joined(separator: " ")
            } catch { if t == asked { (hits, trouble, isLoading) = ([], error.localizedDescription, false) } }
        }
    }

    // MARK: Bringing back

    var pickedItems: [Restore.Item] {
        if let hits { return hits.filter { picked.contains($0.id) }.map { .init($0.entry, path: $0.path) } }
        return rows.filter { picked.contains($0.path) }.map { .init($0.entry, path: $0.path) }
    }
    func bringBack(all: Bool) {
        guard let s = snapshot else { return }
        let items = all ? s.folders.map { Restore.Item($0.entry, path: $0.path) } : pickedItems
        guard !items.isEmpty, let u = model.outside.pickFolders("Pick the folder to put \(all ? "everything" : items.count == 1 ? "“\(items[0].entry.title)”" : "\(items.count) things") into.", "Bring Back", false).first else { return }
        let taken = Restore.taken(items, in: u.path)
        if taken.isEmpty { bring(items, u.path, .keepBoth) } else { ask = Ask(items: items, target: u.path, taken: taken) }
    }
    func bring(_ items: [Restore.Item], _ target: String, _ clash: Restore.Clash) {
        guard !isRestoring, let p = model.plan, let open = model.opener(p) else { return }
        (isRestoring, result, progress, stop) = (true, nil, Progress(), Stop())
        let stop = stop, gate = model.gate(p.id), discard = model.outside.discard
        let watch = Watch(isStopped: { stop.isOn }, tell: { [weak self] x in Task { @MainActor in self?.progress = x } })
        Task {
            do {
                result = try await apart {
                    gate.turn.lock()
                    defer { gate.turn.unlock() }
                    return try Restore.run(try open(), items, to: target, clash: clash, discard: discard, watch: watch)
                }
                resultFolder = target
            } catch { model.say("Bringing back failed: \(error.localizedDescription) What was brought back before that is there.") }
            isRestoring = false
        }
    }
    /// A copy in the app's own folder, only as long as it is looked at.
    func show(_ s: Step) {
        guard s.entry.kind == .file, let shelf else { return }
        guard s.entry.size <= 300 << 20 else { return model.say("“\(s.entry.title)” is too large to look at here. Bring it back instead.") }
        let to = Look.place(model.folder)
        isLoading = true
        Task {
            do {
                let r = try await apart {
                    try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    return try shelf.use { try Restore.run($0, [.init(s.entry, path: s.path)], to: to.path, discard: { _ in }) }
                }
                if r.files == 1, let n = try FileManager.default.contentsOfDirectory(at: to, includingPropertiesForKeys: nil).first { look = Look(url: n, title: s.entry.title) } else { model.say(r.failed.first?.words ?? "The file could not be opened.") }
            } catch { model.say(error.localizedDescription) }
            isLoading = false
        }
    }
    func endLook() { look = nil; Look.cleanUp(model.folder) }
}
