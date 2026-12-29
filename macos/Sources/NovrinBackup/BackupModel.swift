import AppKit
import BackupCore
import NovrinKit
import SwiftUI

/// Can be stopped from the window while it works on a thread of its own.
final class Stop: @unchecked Sendable {
    private let turn = NSLock()
    private var on = false
    var isOn: Bool { turn.withLock { on } }
    func pull() { turn.withLock { on = true } }
}
/// While something is brought back, nothing is thinned out.
final class Gate: @unchecked Sendable {
    let turn = NSLock()
}

@MainActor @Observable final class BackupModel {
    struct Saved: Codable { var owner = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).map { String(format: "%02x", $0) }.joined(); var plans: [Plan] = [] }
    struct Job {
        enum Kind { case backup, sample, everything, thin }
        var kind: Kind, progress = Progress(), stop = Stop(), began = Date.now, isStopping = false
        var title: String { switch kind { case .backup: "Backing up"; case .sample: "Testing a sample"; case .everything: "Testing everything"; case .thin: "Thinning out old states" } }
    }
    enum Sheet: Identifiable {
        case make, open, unlock(UUID, remember: Bool = false), code(UUID), password(UUID)
        var id: String { switch self { case .make: "make"; case .open: "open"; case .unlock(let i, _): "unlock\(i)"; case .code(let i): "code\(i)"; case .password(let i): "password\(i)" } }
    }

    @ObservationIgnored let folder: AppFolder
    @ObservationIgnored var outside: Outside
    @ObservationIgnored private var saved = Saved()
    @ObservationIgnored private var gates: [UUID: Gate] = [:]
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var looking: Set<UUID> = []
    @ObservationIgnored private var again: Set<UUID> = []
    /// Their disk came while the backup was locked, a sheet was open or something else ran.
    @ObservationIgnored private var waiting: Set<UUID> = []
    /// The app is about to quit; nothing new starts.
    @ObservationIgnored private var isEnding = false
    /// Fewer in trials, where nothing is worth protecting.
    @ObservationIgnored var rounds: UInt32?
    var section = Section.backup
    var isLight = false
    var problem: String?
    var messages: [String] = []
    var sheet: Sheet? { didSet { startWaiting() } }
    private(set) var plans: [Plan] = []
    /// The backup that Restore, Tests and Settings are about.
    var current: UUID? { didSet { if current != oldValue { browser.reset(); browser.changed() } } }
    private(set) var keys: [UUID: Keys] = [:]
    private(set) var jobs: [UUID: Job] = [:]
    private(set) var there: [UUID: Bool] = [:]
    private(set) var isBusy = false { didSet { startWaiting() } }
    @ObservationIgnored private(set) lazy var browser = Browser(self)

    init(folder: AppFolder, outside: Outside) { (self.folder, self.outside) = (folder, outside) }

    var plan: Plan? { plans.first { $0.id == current } ?? plans.first }
    func plan(_ id: UUID) -> Plan? { plans.first { $0.id == id } }
    func isOpen(_ p: Plan) -> Bool { keys[p.id] != nil }
    private var store: JSONStore<Saved> { JSONStore(folder: folder, name: "plans.json") }
    private func work(_ p: Plan) -> Work { Work(owner: saved.owner, cache: folder.folder("cache").file(p.id.uuidString)) }
    func gate(_ id: UUID) -> Gate { if let g = gates[id] { return g }; let g = Gate(); gates[id] = g; return g }
    func opener(_ p: Plan) -> (@Sendable () throws -> Repository)? {
        guard let k = keys[p.id] else { return nil }
        let w = work(p)
        return { try w.open(p, k) }
    }

    // MARK: Start and end

    func start() {
        do {
            switch try store.load() {
            case .value(let s): saved = s
            case .missing: try store.save(saved)
            case .damaged(let kept): messages.append("The app's list of backups was damaged and starts anew. The old one was kept as “\(kept.lastPathComponent)”. The backups themselves are not touched: open them again with “Open an Existing Backup”.")
            }
        } catch { problem = "The folder of the app cannot be used: \(error.localizedDescription)"; return }
        plans = saved.plans
        current = plans.first?.id
        Look.cleanUp(folder)
        for p in plans where p.remembers { if let w = outside.password(p.repository.hexText) { Task { await unlock(p.id, .password(w), remember: false, isQuiet: true) } } }
        lookAround()
    }
    /// The clock and the disks. Not in trials that press the buttons themselves.
    func begin() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer?.tolerance = 10
        let c = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.lookAround() } }
        }
        c.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        lookAround(isStart: true)
    }
    /// No more clock.
    func end() { timer?.invalidate(); timer = nil }
    private func save() {
        saved.plans = plans
        do { try store.save(saved) } catch { say("The app cannot write down its settings: \(error.localizedDescription)") }
    }
    func say(_ s: String) { if messages.last != s { messages.append(s) }; if messages.count > 4 { messages.removeFirst() } }
    func change(_ id: UUID, _ body: (inout Plan) -> Void) {
        guard let n = plans.firstIndex(where: { $0.id == id }) else { return }
        var p = plans[n]
        body(&p)
        if p != plans[n] { plans[n] = p; save() }
    }

    /// Looks which places are there. A place that was away and is there now may be waited for; at the start every place may be.
    func lookAround(isStart: Bool = false) {
        for p in plans {
            // A disk that comes while the app is looking is looked for once more
            guard looking.insert(p.id).inserted else { again.insert(p.id); continue }
            let was = there[p.id] ?? false
            Task {
                var now = false
                repeat {
                    again.remove(p.id)
                    now = (try? await apart { _ = try p.spot.open(p.repository) }) != nil
                } while again.contains(p.id)
                (there[p.id], looking) = (now, looking.subtracting([p.id]))
                if now, isStart || !was, timer != nil { waiting.insert(p.id) }
                if !now { waiting.remove(p.id) }
                startWaiting()
            }
        }
    }
    /// What waited for its disk starts as soon as nothing is in the way.
    private func startWaiting() {
        guard sheet == nil, !isBusy, !waiting.isEmpty else { return }
        for id in waiting {
            guard let p = plan(id), p.wantsOnConnect() else { waiting.remove(id); continue }
            if isOpen(p), jobs[id] == nil { waiting.remove(id); startByItself(.backup, id) }
        }
    }
    func tick(_ now: Date = .now) {
        for p in plans where jobs[p.id] == nil && isOpen(p) {
            // The place is looked at only when something is due, so that a sleeping disk may sleep
            let kind: Job.Kind
            if p.isDue(now) { kind = .backup } else if p.isTestDue(now) { kind = p.testsAll ? .everything : .sample } else { continue }
            guard looking.insert(p.id).inserted else { continue }
            Task {
                let isThere = (try? await apart { _ = try p.spot.open(p.repository) }) != nil
                let was = there[p.id] ?? false
                (there[p.id], looking) = (isThere, looking.subtracting([p.id]))
                // It was connected just now, and this look was the first to see it
                if isThere, !was { waiting.insert(p.id); startWaiting() }
                if again.remove(p.id) != nil, !isThere { lookAround() }
                // A place that is not connected is a warning, not a failure
                if isThere { startByItself(kind, p.id) }
                badge()
            }
        }
        badge()
    }
    /// Not while a sheet is open: it may be about the password.
    private func startByItself(_ kind: Job.Kind, _ id: UUID) { if sheet == nil, !isBusy { run(kind, id, byItself: true) } }
    private func badge() { NSApplication.shared.dockTile.badgeLabel = plans.contains { p in warnings(p).contains(where: \.isBad) } ? "!" : nil }
    func warnings(_ p: Plan) -> [Plan.Warning] {
        var w = p.warnings(isThere: there[p.id] ?? true)
        if !isOpen(p) { w.insert(.init(text: p.when == .byHand ? "Locked. Type the password to go on." : "Locked. No backup is made by itself until you type the password.", isBad: true), at: 0) }
        return w
    }

    // MARK: Work

    func run(_ kind: Job.Kind, _ id: UUID, thorough: Bool = false, byItself: Bool = false) {
        guard jobs[id] == nil, !isEnding, let p = plan(id) else { return }
        guard let k = keys[id] else { if !byItself { sheet = .unlock(id) }; return }
        guard kind != .backup || !p.folders.isEmpty else { return say("Pick a folder for this backup first.") }
        let job = Job(kind: kind), stop = job.stop, gate = gate(id), w = work(p)
        jobs[id] = job
        let watch = Watch(isStopped: { stop.isOn }, tell: { [weak self] x in Task { @MainActor in if self?.jobs[id]?.stop === stop { self?.jobs[id]?.progress = x } } })
        Task {
            let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Backup")
            let (after, trouble) = try! await apart { () -> (Plan, (any Error)?) in
                var p = p, holds = false
                defer { if holds { gate.turn.unlock() } }
                do {
                    switch kind {
                    case .backup: try w.backUp(&p, k, thorough: thorough, watch: watch) { holds = gate.turn.try(); return holds }
                    case .sample: try w.test(&p, k, everything: false, watch: watch)
                    case .everything: try w.test(&p, k, everything: true, watch: watch)
                    case .thin: gate.turn.lock(); holds = true; try w.thin(&p, k, watch: watch)
                    }
                    return (p, nil)
                } catch { return (p, error) }
            }
            ProcessInfo.processInfo.endActivity(awake)
            jobs[id] = nil
            change(id) { $0.take(after) }
            if let trouble, trouble as? Trouble != .stopped {
                there[id] = trouble as? Trouble == .gone || trouble as? Trouble == .anotherBackup ? false : there[id]
                // A failed backup is written down in the plan and shown there
                if !byItself, kind != .backup { say("\(job.title) failed: \(trouble.localizedDescription)") }
            } else { there[id] = true }
            if current == id { browser.changed() }
            badge()
            startWaiting()
        }
    }
    #if DEBUG
    func show(_ j: Job, _ id: UUID) { jobs[id] = j }
    #endif
    func stop(_ id: UUID) { jobs[id]?.stop.pull(); jobs[id]?.isStopping = true }
    var isWorking: Bool { !jobs.isEmpty || browser.isRestoring || isBusy }
    /// Stops everything and comes back when it has stopped.
    func finish() async {
        isEnding = true
        for id in jobs.keys { stop(id) }
        browser.stop.pull()
        while isWorking { try? await Task.sleep(for: .milliseconds(50)) }
        browser.reset()
        Look.cleanUp(folder)
    }

    // MARK: Folders and plans

    /// Why a folder cannot be picked, or nil.
    func refusal(_ path: String, among all: [String], place: String?) -> String? {
        if all.contains(path) { return "“\((path as NSString).lastPathComponent)” is picked already." }
        if let o = all.first(where: { path.hasPrefix($0 == "/" ? "/" : $0 + "/") }) { return "This folder is in “\((o as NSString).lastPathComponent)”, which is picked already." }
        if let place, path == place || path.hasPrefix(place + "/") { return "This folder belongs to a backup." }
        return nil
    }
    func add(_ urls: [URL], to all: inout [String], place: String?) {
        for u in urls {
            guard let p = realPath(u.path) else { continue }
            if let r = refusal(p, among: all, place: place) { say(r); continue }
            // Folders inside the new one come along with it
            all.removeAll { $0.hasPrefix(p == "/" ? "/" : p + "/") }
            all.append(p)
        }
    }
    func addFolders(_ id: UUID) {
        guard let p = plan(id) else { return }
        var all = p.folders
        add(outside.pickFolders("Pick folders to back up. They are only read.", "Add", true), to: &all, place: p.spot.path)
        change(id) { $0.folders = all }
    }
    func remove(_ folder: String, _ id: UUID) { change(id) { p in p.folders.removeAll { $0 == folder }; p.leaveOut.removeAll { $0.hasPrefix(folder + "/") } } }
    func leaveOut(_ id: UUID) {
        guard let p = plan(id) else { return }
        for u in outside.pickFolders("Pick folders inside the backed-up ones that are to be left out.", "Leave Out", true) {
            guard let r = realPath(u.path) else { continue }
            if p.folders.contains(where: { r.hasPrefix($0 == "/" ? "/" : $0 + "/") }) { change(id) { if !$0.leaveOut.contains(r) { $0.leaveOut.append(r) } } } else { say("“\(u.lastPathComponent)” is not inside a folder that is backed up.") }
        }
    }

    /// Makes a backup at a new place. Returns what went wrong.
    func make(folders: [String], place: String, password: String, remember: Bool, when: When) async -> String? {
        isBusy = true
        defer { isBusy = false }
        do {
            let r = rounds, (path, id, k) = try await apart { let x = try Repository.create(in: place, password: password, rounds: r); return (x.place.path, x.id, x.keys) }
            var p = Plan(folders: folders, spot: Spot(path: path), repository: id)
            p.when = when
            adopt(p, k, password, remember)
            return nil
        } catch { return error.localizedDescription }
    }
    /// A backup that was made before, for example on another Mac.
    func openExisting(_ path: String, _ secret: Repository.Secret, remember: Bool) async -> String? {
        isBusy = true
        defer { isBusy = false }
        do {
            let (real, id, k, found): (String, Data, Keys, [Snapshot]) = try await apart { () throws -> (String, Data, Keys, [Snapshot]) in
                let place = try Place(realPath(path) ?? path), r: Repository
                switch secret {
                case .password(let w): r = try Repository.open(place, password: w)
                case .code(let c): r = try Repository.open(place, code: c)
                }
                try r.refresh()
                return (place.path, r.id, r.keys, r.states)
            }
            if let old = plans.first(where: { $0.repository == id }) { keys[old.id] = k; current = old.id; return "This backup is in the list already." }
            var p = Plan(folders: [], spot: Spot(path: real), repository: id)
            p.when = .byHand
            // How it was thinned is not known here, and what is deleted does not come back
            p.rule.isOn = false
            p.lastState = found.first?.started
            (p.lastFiles, p.lastBytes) = (found.first?.files ?? 0, found.first?.bytes ?? 0)
            p.states = found.map { .init(name: $0.name, date: $0.started) }
            if case .password(let w) = secret { adopt(p, k, w, remember) } else { adopt(p, k, nil, false) }
            return nil
        } catch { return error.localizedDescription }
    }
    private func adopt(_ p: Plan, _ k: Keys, _ word: String?, _ remember: Bool) {
        plans.append(p)
        (keys[p.id], there[p.id]) = (k, true)
        current = p.id
        save()
        if remember, let word { self.remember(p.id, word) }
    }
    private func remember(_ id: UUID, _ word: String) {
        guard let p = plan(id) else { return }
        do { try outside.remember(p.repository.hexText, word); change(id) { $0.remembers = true } } catch { say("The password could not be put into the Keychain: \(error.localizedDescription)") }
    }
    func forget(_ id: UUID) { guard let p = plan(id) else { return }; outside.forget(p.repository.hexText); change(id) { $0.remembers = false } }
    @discardableResult func unlock(_ id: UUID, _ s: Repository.Secret, remember: Bool, isQuiet: Bool = false) async -> String? {
        guard let p = plan(id) else { return nil }
        isBusy = true
        defer { isBusy = false }
        do {
            let w = work(p)
            keys[id] = try await apart { try w.unlock(p, s) }
            there[id] = true
            if remember, case .password(let word) = s { self.remember(id, word) }
            if current == id { browser.changed() }
            badge()
            return nil
        } catch {
            if isQuiet, error as? Trouble == .wrongPassword { say("The password in the Keychain does not open “\(p.name)” any more. Type it again.") }
            return error.localizedDescription
        }
    }
    func lock(_ id: UUID) { keys[id] = nil; if current == id { browser.reset() }; badge() }
    /// Only from the app's list. The backup stays where it is.
    func takeOut(_ id: UUID) {
        guard jobs[id] == nil, let p = plan(id) else { return }
        outside.forget(p.repository.hexText)
        try? FileManager.default.removeItem(at: folder.folder("cache").file(id.uuidString))
        plans.removeAll { $0.id == id }
        keys[id] = nil
        current = plans.first?.id
        save()
        badge()
    }
    func makeCode(_ id: UUID) async -> Result<String, any Error> {
        guard let p = plan(id), let open = opener(p) else { return .failure(Trouble.wrongPassword) }
        isBusy = true
        defer { isBusy = false }
        let r = rounds, owner = saved.owner
        do { return .success(try await apart { let x = try open(), l = try Lock(x.place, owner: owner); defer { l.release() }; return try x.makeCode(rounds: r) }) } catch { return .failure(error) }
    }
    /// The user has the new sheet: the older one stops working.
    func confirmCode(_ id: UUID, _ code: String) async {
        guard let p = plan(id), let open = opener(p) else { return }
        isBusy = true
        defer { isBusy = false }
        let owner = saved.owner
        do { try await apart { let x = try open(), l = try Lock(x.place, owner: owner); defer { l.release() }; try x.confirm(code: code) } } catch { say("The new recovery sheet works. An older one could not be made useless and may still open the backup: \(error.localizedDescription)") }
    }
    func changePassword(_ id: UUID, from old: Repository.Secret, to new: String) async -> String? {
        guard let p = plan(id) else { return nil }
        isBusy = true
        defer { isBusy = false }
        let r = rounds, owner = saved.owner, w = work(p)
        do {
            let (key, isOldGone) = try await apart { let k = try w.unlock(p, old), x = try w.open(p, k), l = try Lock(x.place, owner: owner); defer { l.release() }; return (k, try x.change(from: old, to: new, rounds: r)) }
            keys[id] = key
            if !isOldGone { say("The new password works, but the old one could not be taken away and may still open the backup. Change the password once more.") }
            if p.remembers { remember(id, new) }
            return nil
        } catch { return error.localizedDescription }
    }
}
extension Data { var hexText: String { map { String(format: "%02x", $0) }.joined() } }
