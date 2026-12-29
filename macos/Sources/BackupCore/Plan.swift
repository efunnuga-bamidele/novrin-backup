import Foundation

/// When a backup is made by itself.
public enum When: Codable, Equatable, Sendable {
    case byHand, hourly, daily(hour: Int, minute: Int), weekly(day: Int, hour: Int, minute: Int), connected

    /// The time after `last` at which a backup is due; nil when it does not go by the clock.
    public func next(after last: Date?, calendar: Calendar = .current) -> Date? {
        let from = last ?? .distantPast
        switch self {
        case .byHand, .connected: return nil
        case .hourly: return last.map { $0 + 3_600 } ?? from
        case .daily(let h, let m): return last == nil ? from : calendar.nextDate(after: from, matching: DateComponents(hour: h, minute: m), matchingPolicy: .nextTime)
        case .weekly(let d, let h, let m): return last == nil ? from : calendar.nextDate(after: from, matching: DateComponents(hour: h, minute: m, weekday: d), matchingPolicy: .nextTime)
        }
    }
}
public enum Every: String, Codable, Sendable, CaseIterable {
    case never, day, week, month
    public var seconds: Double? { switch self { case .never: nil; case .day: 86_400; case .week: 7 * 86_400; case .month: 30 * 86_400 } }
}

/// Where the folder of a backup is, so that it is found again when its disk gets another name.
public struct Spot: Codable, Equatable, Sendable {
    public var path: String
    /// The disk's own number, which stays the same; and the path on the disk.
    public var volume: String?, inside: String?

    public init(path: String) {
        let p = realPath(path) ?? path
        self.path = p
        if let v = try? URL(fileURLWithPath: p).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey]), let id = v.volumeUUIDString, let root = v.volume?.path, p.hasPrefix(root) {
            (volume, inside) = (id, String(p.dropFirst(root.count).drop { $0 == "/" }))
        }
    }
    /// The connected disks, from the system itself: the list of FileManager can lag behind a disk that was connected just now.
    static func mounts() -> [String] {
        var all = Array(repeating: Darwin.statfs(), count: Int(max(0, getfsstat(nil, 0, MNT_NOWAIT))) + 16)
        let n = getfsstat(&all, Int32(all.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        return all.prefix(Int(max(0, n))).filter { $0.f_flags & UInt32(MNT_LOCAL) != 0 }.map { withUnsafeBytes(of: $0.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
    }
    /// Opens the folder when it is there and is the backup with this number. Looks only at its old path and on its own disk.
    public func open(_ id: Data) throws -> Place {
        var other = false
        func attempt(_ p: String) -> Place? {
            guard let x = try? Place(p) else { return nil }
            if (try? Repository.identity(x)) == id { return x }
            // Both key files damaged: said by whoever opens it
            if case .some(Trouble.damagedKeys) = Result(catching: { try Repository.identity(x) }).failure as? Trouble { return x }
            other = true
            return nil
        }
        if let x = attempt(path) { return x }
        if let volume, let inside {
            for m in Self.mounts() where (try? URL(fileURLWithPath: m, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString == volume {
                if let x = attempt(inside.isEmpty ? m : (m as NSString).appendingPathComponent(inside)) { return x }
            }
        }
        throw other ? Trouble.anotherBackup : Trouble.gone
    }
}
extension Result { var failure: Failure? { if case .failure(let e) = self { e } else { nil } } }

/// What the app remembers about one backup.
public struct Plan: Codable, Equatable, Sendable, Identifiable {
    public struct Known: Codable, Equatable, Sendable {
        public var name: String, date: Date
        public init(name: String, date: Date) { (self.name, self.date) = (name, date) }
    }
    public var id = UUID()
    public var folders: [String] = [], leaveOut: [String] = []
    public var spot: Spot, repository: Data
    public var when = When.daily(hour: 20, minute: 0), rule = Rule()
    public var testsAfter = true, testEvery = Every.week, testsAll = false
    /// Warn when the last backup is older than this.
    public var oldDays = 7
    /// The password is in the Keychain because the user switched that on.
    public var remembers = false
    // What happened
    public var made = Date.now
    public var lastState: Date?, lastTry: Date?, lastTrouble: String?
    public var lastFiles: UInt64 = 0, lastBytes: UInt64 = 0, lastAdded: UInt64 = 0
    public var notes: [Omission] = [], noteCount = 0
    public var states: [Known] = []
    /// States that are gone without this app having deleted them.
    public var lost: [Known] = []
    public var tests: [Check.Result] = []
    /// What cannot be brought back, by what is known now.
    public var affected: [Check.Affected] = [], affectedCount = 0
    /// States that are there but do not open; damaged places no file needs; damaged key files. They stay named until that is over.
    public var damagedStates = 0, spots = 0, others: [String] = []
    /// Files that looked unchanged but were different; the next backup reads everything again.
    public var readsAll = false
    public var lastThin: Date?, thinTrouble: String?
    public var size: Int64 = 0, free: Int64?, total: Int64?
    /// The last test that did not come to its end, and why, if it was not the user who stopped it.
    public var lastTestTry: Date?, testTrouble: String?

    public init(folders: [String], spot: Spot, repository: Data) { (self.folders, self.spot, self.repository) = (folders, spot, repository) }
    public var name: String { (spot.path as NSString).pathComponents.dropFirst().first == "Volumes" ? (spot.path as NSString).pathComponents.dropFirst(2).first ?? "Backup" : ((spot.path as NSString).deletingLastPathComponent as NSString).lastPathComponent }
    public var lastSample: Check.Result? { tests.first { $0.kind == .sample } }
    public var lastFull: Check.Result? { tests.first { $0.kind == .everything && !$0.isStopped } }

    /// A time later than now was written while the clock was wrong. Nothing waits for it to come.
    static func isAhead(_ d: Date, _ now: Date) -> Bool { d.timeIntervalSince(now) > 3_600 }
    /// Whether a backup should start now. After a try that failed or was stopped half an hour goes by first.
    public func isDue(_ now: Date = .now, calendar: Calendar = .current) -> Bool {
        guard !folders.isEmpty, let next = when.next(after: lastState.flatMap { Self.isAhead($0, now) ? nil : $0 }, calendar: calendar), next <= now else { return false }
        if let lastTry, lastTry > lastState.flatMap({ Self.isAhead($0, now) ? nil : $0 }) ?? .distantPast, now.timeIntervalSince(lastTry) < 1_800, now >= lastTry { return false }
        return true
    }
    /// Whether it should start because its disk was just connected.
    public func wantsOnConnect(_ now: Date = .now) -> Bool {
        guard !folders.isEmpty else { return false }
        if when == .connected { return lastState.map { now.timeIntervalSince($0) > 3_600 || $0 > now } ?? true }
        return when.next(after: lastState).map { $0 <= now } ?? false
    }
    public func isTestDue(_ now: Date = .now) -> Bool {
        guard lastState != nil, let s = testEvery.seconds else { return false }
        if let lastTestTry, now >= lastTestTry, now.timeIntervalSince(lastTestTry) < 6 * 3_600 { return false }
        let last = tests.first { !$0.isStopped && (!testsAll || $0.kind == .everything) }?.date ?? made
        return now.timeIntervalSince(last) > s || Self.isAhead(last, now)
    }

    /// Takes over what happened in a piece of work, and leaves what the user may have changed meanwhile.
    public mutating func take(_ x: Plan) {
        (lastState, lastTry, lastTrouble) = (x.lastState, x.lastTry, x.lastTrouble)
        (lastFiles, lastBytes, lastAdded) = (x.lastFiles, x.lastBytes, x.lastAdded)
        (notes, noteCount, states, lost, tests) = (x.notes, x.noteCount, x.states, x.lost, x.tests)
        (affected, affectedCount, readsAll, lastThin, thinTrouble) = (x.affected, x.affectedCount, x.readsAll, x.lastThin, x.thinTrouble)
        (damagedStates, spots, others) = (x.damagedStates, x.spots, x.others)
        (size, free, total, spot, lastTestTry, testTrouble) = (x.size, x.free, x.total, x.spot, x.lastTestTry, x.testTrouble)
    }

    public struct Warning: Equatable, Sendable, Identifiable {
        public var text: String, isBad: Bool
        public var id: String { text }
        public init(text: String, isBad: Bool) { (self.text, self.isBad) = (text, isBad) }
    }
    /// Everything the user should know, the worst first. `isThere`: whether the place was found just now.
    public func warnings(isThere: Bool, now: Date = .now) -> [Warning] {
        var w: [Warning] = []
        func bad(_ s: String) { w.append(Warning(text: s, isBad: true)) }
        if affectedCount > 0 { bad("The backup is damaged: \(affectedCount.formatted()) \(affectedCount == 1 ? "file" : "files") cannot be brought back whole. They are named under Tests. If they are still on this Mac, the next backup saves them again.") }
        if damagedStates > 0 { bad("\(damagedStates) \(damagedStates == 1 ? "state" : "states") of the backup \(damagedStates == 1 ? "is damaged and does" : "are damaged and do") not open.") } else if let t = tests.first, t.kind == .sample, !t.others.isEmpty { bad(t.others.joined(separator: " ")) }
        if !others.isEmpty { bad(others.joined(separator: " ")) }
        if readsAll, let t = tests.first(where: { !$0.different.isEmpty }) { bad("\(t.different.count) \(t.different.count == 1 ? "file is" : "files are") not the same in the backup as on this Mac. The next backup reads every file again.") }
        if !lost.isEmpty { bad("\(lost.count) \(lost.count == 1 ? "state is" : "states are") gone from the backup, and this app did not delete \(lost.count == 1 ? "it" : "them").") }
        if let last = lastState, Self.isAhead(last, now) { bad("The last backup has a date in the future: \(last.formatted(date: .abbreviated, time: .shortened)). The clock of this Mac is wrong, or was.") } else if let last = lastState { let d = now.timeIntervalSince(last) / 86_400; if d > Double(oldDays) { bad("The last backup is \(Int(d)) days old.") } } else if !folders.isEmpty { bad("There is no backup yet.") }
        if let lastTrouble { bad("The last try failed: \(lastTrouble)") }
        if let testTrouble { bad("The last test could not be made: \(testTrouble)") }
        if !isThere { w.append(Warning(text: "The place of the backup is not connected.", isBad: lastState.map { now.timeIntervalSince($0) > Double(oldDays) * 86_400 } ?? true)) }
        if let free, let total, lastTrouble != Trouble.full.errorDescription, free < min(10_000_000_000, total / 20) { bad("The disk of the backup is nearly full: \(free.formatted(.byteCount(style: .file))) left.") }
        if noteCount > 0 { w.append(Warning(text: "\(noteCount.formatted()) \(noteCount == 1 ? "thing was" : "things were") not saved, or not well. \(noteCount == 1 ? "It is" : "They are") named below.", isBad: true)) }
        if spots > 0, affectedCount == 0 { w.append(Warning(text: "\(spots.formatted()) damaged \(spots == 1 ? "place was" : "places were") found in the backup. No file is lost by that, but the disk may be failing: make a second backup on another one.", isBad: false)) }
        if let t = tests.first, t.kind == .sample, t.isGood, !t.isStopped, t.files == 0, t.tooLarge > 0 { w.append(Warning(text: "The last sample read no file back, because they are too large for it. “Test Everything” reads them.", isBad: false)) }
        if let thinTrouble { w.append(Warning(text: thinTrouble, isBad: false)) }
        return w
    }
}

/// Does the work for a plan and writes down in it what happened. Runs on the thread it is called on.
public struct Work: Sendable {
    public var owner: String, cache: URL?
    public init(owner: String, cache: URL?) { (self.owner, self.cache) = (owner, cache) }

    public func open(_ p: Plan, _ keys: Keys) throws -> Repository {
        let r = try Repository.open(try p.spot.open(p.repository), keys: keys, id: p.repository, cache: cache)
        try r.refresh()
        return r
    }
    /// The keys, from the password or the code.
    public func unlock(_ p: Plan, _ s: Repository.Secret) throws -> Keys {
        let place = try p.spot.open(p.repository)
        return try { switch s { case .password(let w): try Repository.open(place, password: w); case .code(let c): try Repository.open(place, code: c) } }().keys
    }

    private func lookedAt(_ r: Repository, _ p: inout Plan) throws {
        p.spots = max(p.spots, r.badPacks.count)
        if r.hasLosses { try countDamage(r, &p) }
        remember(r, &p)
    }
    private func remember(_ r: Repository, _ p: inout Plan) {
        let old = p.states + p.lost, there = Set(r.states.map(\.name)).union(r.badStates)
        // What was missing may be back; what is gone without having been deleted here is missing, whenever that is noticed
        p.lost = old.filter { !there.contains($0.name) && !r.removed.contains($0.name) }
        p.states = r.states.map { .init(name: $0.name, date: $0.started) } + r.badStates.compactMap { n in old.first { $0.name == n } }
        p.damagedStates = r.badStates.count
        (p.size, p.free, p.total) = (r.size, r.place.free, r.place.total)
        p.spot.path = r.place.path
    }
    private func add(_ t: Check.Result, _ p: inout Plan) {
        p.tests.insert(t, at: 0)
        // The newest full test stays, however many samples come after it
        let full = p.tests.first { $0.kind == .everything && !$0.isStopped }
        p.tests = Array(p.tests.prefix(60))
        if let full, !p.tests.contains(full) { p.tests.append(full) }
        if !t.different.isEmpty { p.readsAll = true }
    }
    private func countDamage(_ r: Repository, _ p: inout Plan) throws { (p.affected, p.affectedCount) = try Check.known(r) }

    /// A backup, then the test of a sample, then once a day the thinning.
    public func backUp(_ p: inout Plan, _ keys: Keys, thorough: Bool = false, now: Date = .now, watch: Watch = Watch(), mayThin: () -> Bool = { true }) throws {
        let began = Date.now
        p.lastTry = now
        do {
            let r = try open(p, keys)
            try lookedAt(r, &p)
            let lock = try Lock(r.place, owner: owner)
            defer { lock.release(); try? r.saveCache() }
            let b = try Backup.run(r, folders: p.folders, leaveOut: p.leaveOut, thorough: thorough || p.readsAll, lock: lock, watch: watch)
            (p.lastState, p.lastTrouble) = (b.state.started, nil)
            (p.lastFiles, p.lastBytes, p.lastAdded) = (b.state.files, b.state.bytes, b.state.added)
            (p.notes, p.noteCount) = (Array(b.state.notes.prefix(2_000)), Int(b.state.noteCount))
            if thorough || p.readsAll { p.readsAll = false }
            remember(r, &p)
            // The keys were mended at the start
            p.others = []
            // From here on the backup is made; what follows can fail without making it undone
            do {
                if p.testsAfter { let t = try Check.sample(r, after: b, watch: watch); add(t, &p); if !t.isGood || p.affectedCount > 0 { try countDamage(r, &p) } } else if p.affectedCount > 0 { try countDamage(r, &p) }
                if p.rule.isOn, p.lastThin.map({ now.timeIntervalSince($0) > 86_000 || $0 > now }) ?? true, mayThin() { try thin(r, lock, &p, now, watch) }
            } catch Trouble.stopped { } catch { p.thinTrouble = "After the backup something went wrong: \(error.localizedDescription)" }
        } catch {
            // Half an hour from the end of the try, not from its beginning
            p.lastTry = now + Date.now.timeIntervalSince(began)
            if error as? Trouble != .stopped { p.lastTrouble = error.localizedDescription }
            throw error
        }
    }
    private func thin(_ r: Repository, _ lock: Lock, _ p: inout Plan, _ now: Date, _ watch: Watch) throws {
        defer { remember(r, &p) }
        let t = try Thinning.run(r, p.rule, lock: lock, now: now, known: Dictionary(p.states.map { ($0.name, $0.date) }, uniquingKeysWith: { a, _ in a }), mayFree: p.lost.isEmpty, expected: Set(p.states.map(\.name)), watch: watch)
        (p.lastThin, p.thinTrouble) = (now, t.trouble)
        p.spots = max(0, p.spots - t.healed)
        if t.states > 0, p.affectedCount > 0 { try countDamage(r, &p) }
    }
    public func thin(_ p: inout Plan, _ keys: Keys, now: Date = .now, watch: Watch = Watch()) throws {
        let r = try open(p, keys)
        try lookedAt(r, &p)
        let lock = try Lock(r.place, owner: owner)
        defer { lock.release(); try? r.saveCache() }
        try thin(r, lock, &p, now, watch)
    }
    public func test(_ p: inout Plan, _ keys: Keys, everything: Bool, watch: Watch = Watch()) throws {
        do {
            try reallyTest(&p, keys, everything, watch)
            (p.lastTestTry, p.testTrouble) = (p.tests.first?.isStopped == true ? .now : nil, nil)
        } catch {
            (p.lastTestTry, p.testTrouble) = (.now, error as? Trouble == .stopped ? nil : error.localizedDescription)
            throw error
        }
    }
    private func reallyTest(_ p: inout Plan, _ keys: Keys, _ everything: Bool, _ watch: Watch) throws {
        let r = try open(p, keys)
        try lookedAt(r, &p)
        defer { try? r.saveCache() }
        let t = everything ? try Check.everything(r, watch: watch) : try Check.sample(r, watch: watch)
        add(t, &p)
        remember(r, &p)
        if everything {
            p.spots = t.isStopped ? max(p.spots, t.spots) : t.spots
            if !t.isStopped { p.others = t.keyFiles }
        }
        if everything, !t.isStopped { (p.affected, p.affectedCount) = (t.affected, t.affectedCount) } else if !t.isGood || p.affectedCount > 0 { try countDamage(r, &p) }
    }
}
