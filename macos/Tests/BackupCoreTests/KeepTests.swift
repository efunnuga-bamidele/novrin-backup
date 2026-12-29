@testable import BackupCore
import Foundation
import Testing

/// Thinning, the lock, and when something is due.
@Suite struct KeepTests {
    static let cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Europe/Berlin")!; c.firstWeekday = 2; c.minimumDaysInFirstWeek = 4; return c }()
    static func day(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Date { cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))! }

    @Test func theRule() {
        let now = Self.day(2026, 12, 29, 20), all = (0..<24 * 800).map { n in Rule.Dated(name: "\(n)", date: now - Double(n) * 3_600, folders: ["/a"]) }
        let keep = Rule(hours: 48, days: 30, weeks: 52, months: nil).keeps(all, now: now, calendar: Self.cal), kept = all.filter { keep.contains($0.name) }
        func of(_ a: Double, _ b: Double) -> [Rule.Dated] { kept.filter { let x = now.timeIntervalSince($0.date) / 86_400; return x > a && x <= b } }
        #expect(of(-1, 2).count == 49)
        #expect(of(2, 30).count == 28 && of(2, 30).allSatisfy { Self.cal.component(.hour, from: $0.date) == 23 })
        #expect((47...49).contains(Set(of(31, 364).map { Self.cal.component(.weekOfYear, from: $0.date) }).count))
        // For ever: one for each of the 27 months
        #expect(Set(kept.map { Self.cal.dateComponents([.year, .month], from: $0.date) }).count == 27)
        // Using the rule again and again takes nothing more away, and every hour of a year gives the same as at once
        #expect(Rule().keeps(kept, now: now, calendar: Self.cal) == keep)
        var step: [Rule.Dated] = []
        for s in all.reversed() { step.append(s); if Self.cal.component(.hour, from: s.date) == 5 || s.name == "0" { let k = Rule().keeps(step, now: s.date, calendar: Self.cal); step = step.filter { k.contains($0.name) } } }
        #expect(step.filter { now.timeIntervalSince($0.date) < 29 * 86_400 }.map(\.name).sorted() == kept.filter { now.timeIntervalSince($0.date) < 29 * 86_400 }.map(\.name).sorted())
        #expect(Set(step.map { Self.cal.dateComponents([.year, .month], from: $0.date) }).count == 27)
    }
    @Test func whatAlwaysStays() {
        let now = Self.day(2026, 12, 29), none = Rule(hours: 0, days: 0, weeks: 0, months: 0)
        func s(_ n: String, _ days: Double, _ f: Set<String>) -> Rule.Dated { .init(name: n, date: now - days * 86_400, folders: f) }
        let all = [s("new", 1, ["a"]), s("mid", 2, ["a", "b"]), s("old", 900, ["a", "b", "c"]), s("older", 901, ["a", "b", "c"]), s("future", -400, ["a"])]
        #expect(none.keeps(all, now: now) == ["future", "mid", "old"] || none.keeps(all, now: now) == ["future", "new", "mid", "old"])
        #expect(Rule(isOn: false, hours: 0, days: 0, weeks: 0, months: 0).keeps(all, now: now).count == 5)
        #expect(none.keeps([], now: now).isEmpty)
        #expect(Rule().words.contains("for ever") && Rule(months: 1).words.contains("for 1 month"))
    }

    @Test func thinningFreesOnlyWhatNothingNeeds() throws {
        let b = try Box(), r = try b.make()
        r.packSize = 100_000
        var d = Dice(11)
        for n in 0..<10 { b.write("D/f\(n)", d.data(50_000), old: false) }
        for turn in 0..<6 { b.write("D/f\(turn)", d.data(50_000), old: false); try b.save(r, [b.path("D")]) }
        let last = describe(b.path("D")), before = r.size, l = try Lock(r.place, owner: "me")
        let none = Rule(hours: 0, days: 0, weeks: 0, months: 0), t = try Thinning.run(r, none, lock: l)
        #expect(t.states == 5 && t.trouble == nil && t.freed > 200_000 && r.size < before && r.size < 750_000, "\(t) \(r.size)")
        #expect(try Check.everything(try b.open(r)).isGood)
        _ = try b.bring(r, r.states[0], to: "x")
        #expect(describe(b.path("x/D")) == last)
        #expect(try Thinning.run(r, none, lock: l) == Thinning.Result())
    }

    @Test func nothingIsFreedWhenItIsNotKnownWhatIsNeeded() throws {
        let b = try Box(), r = try b.make()
        b.write("D/a", "one"); let one = try b.save(r, [b.path("D")]).state
        b.write("D/a", "two"); b.write("D/s/x", "x"); let two = try b.save(r, [b.path("D")]).state
        let packs = r.packs.count, none = Rule(hours: 0, days: 0, weeks: 0, months: 0)
        // The state that is to stay has a damaged listing
        let sub = try #require(try r.listing(two.folders[0].entry).first { $0.title == "s" })
        let p = try #require(r.packs.first { $0.value.items.contains { $0.id == sub.content[0] } }?.key)
        DamageTests.flip(r.place.path + "/" + Place.pack(p), 41 + 400)
        DamageTests.flip(r.place.path + "/" + Place.pack(p), 45)
        let q = try b.open(r), t = try Thinning.run(q, none, lock: try Lock(r.place, owner: "me"))
        #expect(t.trouble != nil && t.freed == 0 && b.files(r).filter { $0.hasSuffix(".pack") }.count == packs)
        #expect(q.states.map(\.name) == [two.name] && one.name != two.name)
        // A damaged state goes at the age at which a whole one would go
        b.write("D/a", "three"); b.write("D/s/x", "xx")
        try b.save(q, [b.path("D")])
        DamageTests.flip(r.place.path + "/" + Place.state(two.name), 60)
        let m = try b.open(r)
        #expect(m.badStates == [two.name])
        #expect(try Thinning.run(m, none, lock: try Lock(r.place, owner: "me")).trouble != nil)
        let u = try Thinning.run(m, none, lock: try Lock(r.place, owner: "me"), known: [two.name: two.started])
        #expect(u.states == 1 && m.badStates.isEmpty)
    }

    @Test func aFullDiskStopsNoDeleting() throws {
        let b = try Box(), r = try b.make()
        r.packSize = 100_000
        var d = Dice(12)
        for n in 0..<6 { b.write("D/f\(n)", d.data(30_000), old: false) }
        try b.save(r, [b.path("D")])
        for n in 0..<5 { b.write("D/f\(n)", d.data(30_000), old: false) }
        try b.save(r, [b.path("D")])
        r.place.before = { if case .write(_, let n) = $0, n > 1_000 { throw Trouble.full } }
        let l = try Lock(r.place, owner: "me"), t = try Thinning.run(r, Rule(hours: 0, days: 0, weeks: 0, months: 0), lock: l)
        #expect(t.states == 1 && t.freed > 0)
        #expect(try b.bring(try b.open(r), r.states[0], to: "x").isWhole)
        #expect(!b.files(r).contains { $0.hasSuffix(".part") })
    }

    @Test func onlyOneWrites() throws {
        let b = try Box(), r = try b.make(), mine = try Lock(r.place, owner: "me")
        #expect(throws: Trouble.busy) { try Lock(r.place, owner: "other") }
        // The own one from before a crash
        let again = try Lock(r.place, owner: "me")
        #expect(throws: Trouble.busy) { try mine.confirm() }
        mine.release()
        try again.confirm()
        // No sign of life for more than an hour
        b.age(r.place.path + "/lock", 3_700)
        let other = try Lock(r.place, owner: "other")
        #expect(throws: Trouble.busy) { try again.confirm() }
        b.write("D/a", "a")
        #expect(throws: Trouble.busy) { try Backup.run(r, folders: [b.path("D")], lock: again) }
        #expect(throws: Trouble.busy) { try Thinning.run(r, Rule(), lock: again) }
        // Taken over in the middle: no state is written
        b.write("D/b", "b")
        #expect(throws: Trouble.busy) { try Backup.run(r, folders: [b.path("D")], lock: other) { p in if p.hasSuffix("/b") { b.age(r.place.path + "/lock", 3_700); _ = try? Lock(r.place, owner: "third") } } }
        #expect(r.states.isEmpty)
        try r.refresh()
        #expect(r.states.isEmpty)
        try Data("rubbish".utf8).write(to: URL(fileURLWithPath: r.place.path + "/lock"))
        #expect(throws: Trouble.busy) { try Lock(r.place, owner: "me") }
    }
    @Test func packsThatVanishMeanwhile() throws {
        let b = try Box(), r = try b.make()
        b.write("D/a", "a"); try b.save(r, [b.path("D")])
        b.write("D/b", "b")
        #expect(throws: Trouble.self) { let l = try Lock(r.place, owner: "me"); return try Backup.run(r, folders: [b.path("D")], lock: l) { p in if p.hasSuffix("/b") { for f in b.files(r) where f.hasSuffix(".pack") { try? FileManager.default.removeItem(atPath: r.place.path + "/" + f) } } } }
        #expect(try b.open(r).states.count == 1)
    }

    @Test func whenItIsDue() {
        var p = Plan(folders: ["/a"], spot: Spot(path: "/nowhere"), repository: Data())
        let c = Self.cal, now = Self.day(2026, 12, 29, 19, 30)
        func due(_ w: When, _ last: Date?, _ at: Date = now) -> Bool { p.when = w; p.lastState = last; return p.isDue(at, calendar: c) }
        #expect(due(.hourly, nil) && due(.hourly, now - 3_601) && !due(.hourly, now - 3_500))
        let eight = When.daily(hour: 20, minute: 0)
        #expect(!due(eight, Self.day(2026, 12, 28, 20, 1)) && due(eight, Self.day(2026, 12, 28, 20, 1), Self.day(2026, 12, 29, 20, 0)))
        #expect(due(eight, Self.day(2026, 12, 28, 19, 0)), "made up for")
        #expect(due(.weekly(day: 1, hour: 9, minute: 0), Self.day(2026, 12, 26)) && !due(.weekly(day: 1, hour: 9, minute: 0), Self.day(2026, 12, 27)))
        #expect(!due(.byHand, nil) && !due(.connected, nil))
        // The hour that does not exist in spring
        #expect(due(.daily(hour: 2, minute: 30), Self.day(2027, 3, 27, 3), Self.day(2027, 3, 28, 4)))
        // After a failure half an hour goes by
        p.lastTrouble = "x"; p.lastTry = now - 600
        #expect(!due(.hourly, nil))
        p.lastTry = now - 1_900
        #expect(due(.hourly, nil))
        p.when = .connected; p.lastState = now - 7_200
        #expect(p.wantsOnConnect(now))
        p.lastState = now - 600
        #expect(!p.wantsOnConnect(now))
        p.folders = []
        #expect(!p.wantsOnConnect(now) && !p.isDue(now))
    }
    @Test func warnings() {
        var p = Plan(folders: ["/a"], spot: Spot(path: "/Volumes/Blue/Novrin Backup"), repository: Data())
        let now = Date.now
        func texts(_ there: Bool = true) -> String { p.warnings(isThere: there, now: now).map(\.text).joined(separator: "\n") }
        #expect(p.name == "Blue" && texts().contains("no backup yet"))
        p.lastState = now - 86_400
        #expect(p.warnings(isThere: true, now: now).isEmpty && texts(false).contains("not connected"))
        #expect(p.warnings(isThere: false, now: now).allSatisfy { !$0.isBad })
        p.lastState = now - 8 * 86_400
        #expect(texts().contains("8 days old") && p.warnings(isThere: false, now: now).allSatisfy(\.isBad))
        (p.free, p.total, p.affectedCount, p.noteCount, p.lost, p.lastTrouble) = (1_000_000, 1_000_000_000, 3, 2, [.init(name: "s", date: now)], "x")
        for t in ["nearly full", "3 files cannot be brought back", "2 things were not saved", "1 state is gone", "failed: x"] { #expect(texts().contains(t)) }
    }

    @Test func aWrongClock() {
        var p = Plan(folders: ["/a"], spot: Spot(path: "/nowhere"), repository: Data())
        let now = Date.now
        (p.when, p.lastState) = (.hourly, now + 4 * 365 * 86_400)
        #expect(p.isDue(now) && p.warnings(isThere: true, now: now).contains { $0.isBad && $0.text.contains("in the future") })
        // A try that was stopped waits here too
        p.lastTry = now - 60
        #expect(!p.isDue(now) && p.isDue(now + 1_900))
        p.lastTry = nil
        p.lastState = now + 60
        #expect(!p.isDue(now) && p.warnings(isThere: true, now: now).isEmpty)
        (p.lastState, p.made) = (now, now + 4 * 365 * 86_400)
        #expect(p.isTestDue(now))
    }

    /// A state that was moved away by mistake comes back whole.
    @Test func whatAMissingStateNeedsStays() throws {
        let b = try Box(), r = try b.make(), w = Work(owner: "me", cache: nil)
        var p = Plan(folders: [b.path("D")], spot: Spot(path: r.place.path), repository: r.id)
        p.rule = Rule(isOn: false)
        let keys = try w.unlock(p, .password(word))
        b.write("D/a", "one"); try w.backUp(&p, keys)
        b.write("D/a", "two"); b.write("D/b", "new"); try w.backUp(&p, keys)
        let old = try #require(p.states.min { $0.date < $1.date }), file = r.place.path + "/" + Place.state(old.name)
        try FileManager.default.moveItem(atPath: file, toPath: b.path("aside"))
        p.rule = Rule(hours: 0, days: 0, weeks: 0, months: 0)
        try w.thin(&p, keys)
        #expect(p.lost.count == 1 && p.thinTrouble?.contains("missing") == true)
        try FileManager.default.moveItem(atPath: b.path("aside"), toPath: file)
        // As after a new start of the app, with dates as its list writes them
        p.rule.isOn = false
        let e = JSONEncoder(), d = JSONDecoder()
        (e.dateEncodingStrategy, d.dateDecodingStrategy) = (.iso8601, .iso8601)
        p = try d.decode(Plan.self, from: e.encode(p))
        try w.test(&p, keys, everything: true)
        #expect(p.lost.isEmpty && p.tests[0].isGood && p.states.count == 2)
        let q = try b.open(r)
        #expect(try b.bring(q, q.states[1], to: "x").isWhole)
        #expect(b.read("x/D/a") == Data("one".utf8))
        // Known about: then the space is freed
        try FileManager.default.removeItem(atPath: file)
        try w.test(&p, keys, everything: false)
        #expect(p.lost.count == 1)
        p.lost = []; p.rule.isOn = true
        try w.thin(&p, keys)
        #expect(p.thinTrouble == nil)
        #expect(try Check.everything(try b.open(r)).isGood)
    }

    /// It goes away in the middle of a backup, after the app has looked.
    @Test func aStateThatGoesWhileTheBackupRuns() throws {
        let b = try Box(), r = try b.make(), w = Work(owner: "me", cache: nil)
        var p = Plan(folders: [b.path("D")], spot: Spot(path: r.place.path), repository: r.id)
        p.rule.isOn = false
        let keys = try w.unlock(p, .password(word))
        b.write("D/a", "one"); try w.backUp(&p, keys)
        let file = r.place.path + "/" + Place.state(p.states[0].name), aside = b.path("aside")
        p.rule.isOn = true
        b.write("D/a", "two")
        try w.backUp(&p, keys) { try! FileManager.default.moveItem(atPath: file, toPath: aside); return true }
        #expect(p.lost.count == 1 && p.thinTrouble != nil && p.states.count == 1)
        try FileManager.default.moveItem(atPath: aside, toPath: file)
        try w.test(&p, keys, everything: true)
        #expect(p.lost.isEmpty && p.states.count == 2 && p.tests[0].isGood)
    }
    /// The damaged place goes once everything in its pack is whole elsewhere, and the warning with it.
    @Test func healedDamageGoes() throws {
        let b = try Box(), r = try b.make(), w = Work(owner: "me", cache: URL(fileURLWithPath: b.path("cache")))
        var p = Plan(folders: [b.path("D")], spot: Spot(path: r.place.path), repository: r.id), d = Dice(31)
        p.rule.isOn = false
        let keys = try w.unlock(p, .password(word))
        b.write("D/a", d.data(100_000)); b.write("D/b", d.data(100_000)); try w.backUp(&p, keys)
        let pack = try #require(try b.open(r).packs.first { $0.value.kind == 1 }?.key), file = r.place.path + "/" + Place.pack(pack)
        DamageTests.flip(file, 50_000)
        try w.test(&p, keys, everything: true)
        #expect(p.affectedCount == 1)
        // Not whole anywhere else yet: the pack stays
        try w.thin(&p, keys)
        #expect(FileManager.default.fileExists(atPath: file) && p.spots == 1)
        try w.backUp(&p, keys)
        #expect(p.affectedCount == 0 && p.spots == 1)
        try w.thin(&p, keys)
        #expect(!FileManager.default.fileExists(atPath: file) && p.spots == 0)
        try w.test(&p, keys, everything: true)
        #expect(p.tests[0].isGood && p.states.count == 2)
        let q = try b.open(r)
        for s in q.states { #expect(try b.bring(q, s, to: s.name).isWhole); #expect(b.read(s.name + "/D/a") == b.read("D/a") && b.read(s.name + "/D/b") == b.read("D/b")) }
    }

    /// Damage stays named until it is over, however many good samples come after it.
    @Test func damageStaysNamed() throws {
        let b = try Box(), r = try b.make(), w = Work(owner: "me", cache: URL(fileURLWithPath: b.path("cache")))
        var p = Plan(folders: [b.path("D")], spot: Spot(path: r.place.path), repository: r.id)
        p.rule.isOn = false
        let keys = try w.unlock(p, .password(word))
        func bad() -> String { p.warnings(isThere: true).map(\.text).joined(separator: "\n") }
        b.write("D/a", "one"); try w.backUp(&p, keys)
        #expect(bad().isEmpty)
        // A state: noticed by the next backup, without a full test, and still named after the one after that
        DamageTests.flip(r.place.path + "/" + Place.state(p.states[0].name), 60)
        for _ in 0..<2 { b.write("D/a", "\(UUID())"); try w.backUp(&p, keys); #expect(p.tests[0].isGood && bad().contains("1 state of the backup is damaged"), "\(bad())") }
        // A pack that is gone
        let q = try b.open(r), needs = try #require(try q.listing(q.states[0].folders[0].entry).first).content[0]
        let pack = try #require(q.packs.first { $0.value.items.contains { $0.id == needs } }?.key), file = r.place.path + "/" + Place.pack(pack), was = p.affectedCount
        try FileManager.default.moveItem(atPath: file, toPath: b.path("aside"))
        b.write("D/a", "\(UUID())"); try w.backUp(&p, keys)
        #expect(was == 0 && p.affectedCount == 1 && bad().contains("1 file cannot"))
        try FileManager.default.moveItem(atPath: b.path("aside"), toPath: file)
        try w.test(&p, keys, everything: true)
        #expect(p.affectedCount == 0 && p.damagedStates == 1)
        // The keys, until a backup has mended them
        DamageTests.flip(r.place.path + "/keys-copy", 30)
        try w.test(&p, keys, everything: true); try w.test(&p, keys, everything: false)
        #expect(bad().contains("keys-copy"))
        try w.backUp(&p, keys)
        #expect(!bad().contains("keys-copy"))
    }

    /// Three copies of a block, one of them rotten without anybody knowing: a good one stays.
    @Test func surplusPacksDoNotVouchForEachOther() throws {
        let b = try Box()
        var d = Dice(21)
        let data = d.data(200_000)
        b.write("D/a", data)
        let r = try b.make(), s = try b.save(r, [b.path("D")]).state
        let id = try #require(try r.listing(s.folders[0].entry).first).content[0]
        // The first copy is in the largest pack, which is the one kept
        for n in 0..<3 { if n == 0 { try r.putAgain(d.data(100_000), r.keys.id(of: d.data(1)), .contents) }; try r.putAgain(data, id, .contents); try r.flush() }
        let home = try #require(r.packs.filter { $0.value.items.contains { $0.id == id } }.max { $0.value.size < $1.value.size }?.key), at = r.packs[home]!.items.firstIndex { $0.id == id }!
        #expect(r.packs.values.filter { $0.items.contains { $0.id == id } }.count == 4)
        DamageTests.flip(r.place.path + "/" + Place.pack(home), at == 0 ? 1_000 : 150_000)
        let q = try b.open(r), l = try Lock(q.place, owner: "me")
        _ = try Thinning.run(q, Rule(hours: 0, days: 0, weeks: 0, months: 0), lock: l)
        #expect(try b.bring(try b.open(r), s, to: "x").isWhole)
        #expect(b.read("x/D/a") == data)
    }

    /// The whole work as the app does it.
    @Test func theWorkForAPlan() throws {
        let b = try Box(), r = try b.make(), w = Work(owner: "me", cache: URL(fileURLWithPath: b.path("cache")))
        b.write("D/a", "aaa"); b.write("D/b", "bbb")
        var p = Plan(folders: [b.path("D")], spot: Spot(path: r.place.path), repository: r.id)
        #expect(throws: Trouble.wrongPassword) { try w.unlock(p, .password("no")) }
        let keys = try w.unlock(p, .password(word))
        try w.backUp(&p, keys)
        #expect(p.lastState != nil && p.lastFiles == 2 && p.lastTrouble == nil && p.tests.count == 1 && p.tests[0].withOriginal == 2 && p.states.count == 1 && p.lastThin != nil)
        #expect(!FileManager.default.fileExists(atPath: r.place.path + "/lock"))
        // A state deleted by hand is missed, but not one that the app itself thinned out
        try w.backUp(&p, keys)
        #expect(p.states.count == 2 && p.lost.isEmpty)
        try FileManager.default.removeItem(atPath: r.place.path + "/" + Place.state(p.states[1].name))
        try w.backUp(&p, keys)
        #expect(p.lost.count == 1 && p.states.count == 2)
        p.lost = []; p.rule = Rule(hours: 0, days: 0, weeks: 0, months: 0)
        try w.thin(&p, keys)
        try w.backUp(&p, keys)
        #expect(p.lost.isEmpty)
        // Damage is found, named, mended by the next backup, and then no longer named
        let pack = b.files(r).filter { $0.hasSuffix(".pack") }.map { r.place.path + "/" + $0 }.first { f in (try? Repository.open(r.place, keys: keys, id: r.id)).map { (try? $0.refresh()) != nil && $0.packs[Place.bare((f as NSString).lastPathComponent, ".pack")!]?.kind == 1 } ?? false }
        DamageTests.flip(try #require(pack), 41)
        try w.test(&p, keys, everything: true)
        #expect(p.affectedCount == 1 && p.tests[0].kind == .everything && !p.tests[0].isGood)
        try w.backUp(&p, keys)
        #expect(p.affectedCount == 0 && p.affected.isEmpty, "\(p.affected)")
        #expect(p.lastFull?.affectedCount == 1, "what was found then stays written down")
        try w.test(&p, keys, everything: true)
        #expect(p.affectedCount == 0)
        // Another backup at the same place is not taken for this one
        try FileManager.default.moveItem(atPath: r.place.path, toPath: b.path("disk/moved"))
        let other = try b.make()
        #expect(other.place.path == r.place.path)
        #expect(throws: Trouble.anotherBackup) { try w.backUp(&p, keys) }
        #expect(p.lastTrouble == Trouble.anotherBackup.errorDescription)
        try FileManager.default.removeItem(atPath: other.place.path)
        #expect(throws: Trouble.gone) { try w.backUp(&p, keys) }
        let saved = try JSONDecoder().decode(Plan.self, from: JSONEncoder().encode(p))
        #expect(saved == p)
    }
}
