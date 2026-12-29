import Foundation

/// Which old states stay. See “Thinning” in docs/design.md.
public struct Rule: Codable, Equatable, Sendable {
    public var isOn = true
    /// Every state of the last hours, then one for each day, week and month.
    public var hours = 48, days = 30, weeks = 52
    /// nil: for ever.
    public var months: Int?
    public init(isOn: Bool = true, hours: Int = 48, days: Int = 30, weeks: Int = 52, months: Int? = nil) { (self.isOn, self.hours, self.days, self.weeks, self.months) = (isOn, hours, days, weeks, months) }

    public var words: String {
        guard isOn else { return "All states are kept. The backup only grows." }
        let last = months.map { $0 == 0 ? "" : ", then the last one of each month for \($0) \($0 == 1 ? "month" : "months")" } ?? ", then the last one of each month for ever"
        return "Keeps all states of the last \(hours) \(hours == 1 ? "hour" : "hours"), then the last one of each day for \(days) \(days == 1 ? "day" : "days"), then the last one of each week for \(weeks) \(weeks == 1 ? "week" : "weeks")\(last). The newest state always stays, and so does the newest state of every folder."
    }

    struct Dated { var name: String, date: Date, folders: Set<String> }
    /// The names of the states that stay. Those with a date in the future stay as well.
    func keeps(_ all: [Dated], now: Date, calendar: Calendar = .current) -> Set<String> {
        guard isOn else { return Set(all.map(\.name)) }
        let sorted = all.sorted { $0.date > $1.date }
        var keep = Set(sorted.prefix(1).map(\.name)), folders = Set<String>(), taken = Set<String>()
        for s in sorted {
            if !s.folders.isSubset(of: folders) { keep.insert(s.name); folders.formUnion(s.folders) }
            let age = now.timeIntervalSince(s.date), c = calendar.dateComponents([.era, .year, .month, .day, .yearForWeekOfYear, .weekOfYear], from: s.date)
            if age <= Double(hours) * 3_600 { keep.insert(s.name) }
            // The first one met is the last one of its day, week or month
            if taken.insert("d \(c.era!) \(c.year!) \(c.month!) \(c.day!)").inserted, age <= Double(days) * 86_400 { keep.insert(s.name) }
            if taken.insert("w \(c.yearForWeekOfYear!) \(c.weekOfYear!)").inserted, age <= Double(weeks) * 7 * 86_400 { keep.insert(s.name) }
            if taken.insert("m \(c.era!) \(c.year!) \(c.month!)").inserted {
                guard let months else { keep.insert(s.name); continue }
                if let d = calendar.dateComponents([.month], from: s.date, to: now).month, d < months { keep.insert(s.name) }
            }
        }
        return keep
    }
}

public enum Thinning {
    public struct Result: Equatable, Sendable, Codable {
        public var states = 0, freed: Int64 = 0
        /// Damaged places that went with their packs, because everything needed is whole elsewhere.
        public var healed = 0
        /// Why no space was freed.
        public var trouble: String?
        public init() {}
    }

    /// Deletes the states the rule does not keep, then the packs that no state needs any more.
    /// `mayFree`: false while states are missing that the app did not delete. They may come back, so then nothing is deleted.
    /// `expected`: the states that were there when the app last looked, to notice one that went away since.
    /// `known`: dates of states whose file is damaged, as the app remembers them.
    public static func run(_ repo: Repository, _ rule: Rule, lock: Lock, now: Date = .now, known: [String: Date] = [:], mayFree: Bool = true, expected: Set<String> = [], watch: Watch = Watch()) throws -> Result {
        var r = Result()
        try lock.confirm()
        try repo.refresh()
        guard mayFree, expected.isSubset(of: Set(repo.states.map(\.name)).union(repo.badStates)) else {
            r.trouble = "States are missing that this app did not delete. Nothing is thinned out until they are back or you say that you know about them."
            return r
        }
        try repo.removeParts()
        let whole = repo.states.map { Rule.Dated(name: $0.name, date: $0.started, folders: Set($0.folders.map(\.path))) }
        let keep = rule.keeps(whole, now: now)
        for s in repo.states.reversed() where !keep.contains(s.name) {
            try watch.check()
            try lock.renew()
            try lock.confirm()
            try repo.remove(state: s.name)
            r.states += 1
        }
        // A damaged state goes when a whole one of its age would go
        if rule.isOn {
            for name in repo.badStates { if let d = known[name], !rule.keeps(whole + [.init(name: name, date: d, folders: [])], now: now).contains(name) { try lock.confirm(); try repo.remove(state: name); r.states += 1 } }
        }
        try repo.place.flushFolder("states")
        guard repo.badStates.isEmpty else { r.trouble = "A state is damaged, so it is not known what it needs. No space was freed."; return r }

        // Every block that any state needs, read anew from the target
        let needed: Set<BlockID>
        do { needed = try needs(repo, watch: watch) } catch let e as Trouble {
            switch e {
            case .damaged, .missing: r.trouble = "A listing is damaged, so it is not known what its state needs. No space was freed."; return r
            default: throw e
            }
        }
        // A block in two packs is needed in one of them only
        var home: Set<BlockID> = [], gone: [String] = [], thin: [String] = []
        for (name, k) in repo.packs.sorted(by: { $0.value.size > $1.value.size }) {
            var alive: Int64 = 0
            for (n, i) in k.items.enumerated() where needed.contains(i.id) && !k.bad.contains(Int32(n)) && home.insert(i.id).inserted { alive += Int64(i.length) + 16 }
            // A damaged pack is written anew when what is damaged in it is not needed or whole elsewhere. Otherwise it stays: it may read well again
            if !k.bad.isEmpty {
                if try k.items.enumerated().allSatisfy({ n, i in try !k.bad.contains(Int32(n)) || !needed.contains(i.id) || repo.isWhole(i.id, besides: [name]) }) { thin.append(name) }
                continue
            }
            if alive == 0 { gone.append(name) } else if alive < (k.size - Pack.head) / 2 { thin.append(name) }
        }
        // `home` counted blocks of damaged packs too; a pack that only repeats those is deleted, since the block there is whole as far as is known.
        // To be sure it is read before its twin goes.
        // Packs that go cannot vouch for each other
        var going: Set<String> = []
        for name in gone where try holds(repo, name, going, needed, watch) { going.insert(name) }
        gone = gone.filter(going.contains)

        // Needed blocks of packs that are mostly empty move into new packs
        var moved: [String] = []
        if !thin.isEmpty {
            do {
                let before = Set(repo.packs.keys)
                for name in thin {
                    try watch.check()
                    try lock.renew()
                    if try repo.move(name, needed) { moved.append(name) }
                }
                try repo.flush()
                // Read back before the old ones go
                for name in repo.packs.keys where !before.contains(name) {
                    let bad = try Check.pack(repo, name, watch: watch) { _ in }
                    guard bad.isEmpty else { throw Trouble.damaged(Place.pack(name)) }
                }
            } catch {
                repo.dropUnfinished()
                if case Trouble.full = error { moved = [] } else { throw error }
            }
        }
        for name in gone + moved {
            try watch.check()
            try lock.renew()
            try lock.confirm()
            r.freed += repo.packs[name]?.size ?? 0
            r.healed += repo.packs[name]?.bad.count ?? 0
            try repo.remove(packs: [name])
        }
        return r
    }

    /// Whether every needed block of this pack is also whole in another one that stays.
    private static func holds(_ repo: Repository, _ name: String, _ going: Set<String>, _ needed: Set<BlockID>, _ watch: Watch) throws -> Bool {
        for i in repo.packs[name]!.items where needed.contains(i.id) {
            try watch.check()
            guard try repo.isWhole(i.id, besides: going.union([name])) else { return false }
        }
        return true
    }

    /// All blocks that all states need. Throws when a listing cannot be read.
    static func needs(_ repo: Repository, watch: Watch) throws -> Set<BlockID> {
        var all: Set<BlockID> = [], done: Set<[BlockID]> = []
        func walk(_ e: Entry) throws {
            all.formUnion(e.needs)
            guard e.kind == .folder, done.insert(e.content).inserted else { return }
            try watch.check()
            for c in try repo.listing(e, fresh: true) { try walk(c) }
        }
        for s in repo.states { for f in try repo.readState(s.name).folders { try walk(f.entry) } }
        return all
    }
}

extension Repository {
    /// Copies the needed blocks of a pack into a new one. False when one of them cannot be read.
    func move(_ name: String, _ needed: Set<BlockID>) throws -> Bool {
        guard let k = packs[name] else { return false }
        for i in k.items where needed.contains(i.id) {
            guard let plain = try? read(i.id) else { if !place.isThere { throw Trouble.gone }; return false }
            try putAgain(plain, i.id, Pack.Kind(rawValue: k.kind) ?? .contents)
        }
        return true
    }
}
