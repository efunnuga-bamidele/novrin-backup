@testable import BackupCore
import Foundation
import Testing

/// A disk image of its own, shown nowhere, and thrown away at the end.
final class Image: @unchecked Sendable {
    let mount: String, file: String
    private(set) var isIn = false
    init(_ b: Box, _ name: String, _ kind: String, megabytes: Int) throws {
        (file, mount) = (b.path(name + ".dmg"), b.folder("mount " + name))
        let r = run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-fs", kind, "-volname", "Novrin Test", "-layout", "NONE", file])
        guard r.status == 0 else { throw Trouble.file("hdiutil: \(r.text)", 0) }
        try connect()
    }
    func connect(at other: String? = nil) throws {
        let r = run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", other ?? mount, file])
        guard r.status == 0 else { throw Trouble.file("hdiutil: \(r.text)", 0) }
        isIn = true
    }
    func pull(_ at: String? = nil) { guard isIn else { return }; for _ in 0..<5 where run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", at ?? mount]).status != 0 { usleep(200_000) }; isIn = false }
    deinit { pull() }
}

@Suite struct DiskTests {
    @Test(arguments: ["APFS", "HFS+", "ExFAT"]) func aFullDisk(_ kind: String) throws {
        let b = try Box(), i = try Image(b, "small", kind, megabytes: kind == "APFS" ? 60 : 40)
        defer { i.pull() }
        var d = Dice(1)
        b.write("D/first", d.data(1_000_000))
        let r = try Repository.create(in: i.mount, password: word, rounds: few), one = try b.save(r, [b.path("D")]).state
        for n in 0..<8 { b.write("D/f\(n)", d.data(8_000_000)) }
        r.packSize = 5_000_000
        #expect(throws: Trouble.full) { try b.save(r, [b.path("D")]) }
        let q = try b.open(r)
        #expect(q.states.map(\.name) == [one.name] && q.badStates.isEmpty)
        #expect(try Check.everything(q).isGood)
        #expect(try b.bring(q, q.states[0], to: "x").isWhole)
        #expect(!b.files(r).contains { $0.hasSuffix(".part") && !$0.contains("._") }, "unfinished files are taken away: \(b.files(r))")
        // Cleaning up makes room again, and what fits is saved
        let l = try Lock(q.place, owner: "me")
        #expect(try Thinning.run(q, Rule(), lock: l).freed > 4_000_000)
        l.release()
        for n in 2..<8 { try FileManager.default.removeItem(atPath: b.path("D/f\(n)")) }
        let two = try b.save(q, [b.path("D")]).state
        _ = try b.bring(q, two, to: "y")
        #expect(describe(b.path("y/D")) == describe(b.path("D")))
    }

    @Test(arguments: ["APFS", "HFS+", "ExFAT"]) func theDiskIsPulledOut(_ kind: String) throws {
        let b = try Box(), i = try Image(b, "out", kind, megabytes: 80)
        defer { i.pull() }
        var d = Dice(2)
        for n in 0..<6 { b.write("D/f\(n)", d.data(3_000_000)) }
        let r = try Repository.create(in: i.mount, password: word, rounds: few), one = try b.save(r, [b.path("D")]).state, before = describe(b.path("D"))
        for n in 0..<6 { b.write("D/f\(n)", d.data(3_000_000)) }
        let now = describe(b.path("D"))
        r.packSize = 2_000_000
        var step = 0
        r.place.before = { _ in step += 1; if step == 14 { i.pull() } }
        #expect(throws: Trouble.gone) { try b.save(r, [b.path("D")]) }
        #expect(step >= 14)
        // Nothing was written into the empty folder that is left there
        #expect(try FileManager.default.contentsOfDirectory(atPath: i.mount).isEmpty)
        #expect(throws: Trouble.gone) { try r.refresh() }
        #expect(describe(b.path("D")) == now)
        try i.connect()
        let q = try Repository.open(try Place(r.place.path), password: word)
        try q.refresh()
        #expect(q.states.map(\.name) == [one.name])
        #expect(try Check.everything(q).isGood)
        _ = try b.bring(q, q.states[0], to: "x")
        #expect(describe(b.path("x/D")) == before)
        let two = try b.save(q, [b.path("D")]).state
        _ = try b.bring(q, two, to: "y")
        #expect(describe(b.path("y/D")) == now)
        // Pulled out while it is read back: not taken for damage
        var p = Plan(folders: [b.path("D")], spot: Spot(path: r.place.path), repository: r.id)
        p.lastState = .now
        final class Once: @unchecked Sendable { var n = 0 }
        let o = Once(), w = Work(owner: "me", cache: nil)
        #expect(throws: Trouble.gone) { try w.test(&p, q.keys, everything: true, watch: Watch(isStopped: { o.n += 1; if o.n == 8 { i.pull() }; return false })) }
        #expect(p.affectedCount == 0 && p.tests.isEmpty)
    }

    @Test func theDiskOfTheOriginalsIsPulledOut() throws {
        let b = try Box(), i = try Image(b, "src", "APFS", megabytes: 60)
        defer { i.pull() }
        var d = Dice(3)
        for n in 0..<6 { try d.data(2_000_000).write(to: URL(fileURLWithPath: i.mount + "/f\(n)")) }
        b.write("Here/h", "h")
        let r = try b.make(), l = try Lock(r.place, owner: "me"), whole = try Backup.run(r, folders: [i.mount, b.path("Here")], lock: l).state
        #expect(whole.files == 7)
        for n in 0..<6 { try d.data(2_000_000).write(to: URL(fileURLWithPath: i.mount + "/f\(n)")) }
        let s = try Backup.run(r, folders: [i.mount, b.path("Here")], lock: l) { p in if p.hasSuffix("/f2") { i.pull() } }.state
        #expect(s.folders.map(\.path) == [b.path("Here")] && s.notes.contains { $0.reason == .noFolder && $0.path == i.mount }, "\(s.notes)")
        // The last state that had the folder stays, whatever the rule says
        _ = try Thinning.run(r, Rule(hours: 0, days: 0, weeks: 0, months: 0), lock: l)
        #expect(Set(r.states.map(\.name)) == [whole.name, s.name])
    }

    @Test func theDiskGetsAnotherName() throws {
        let b = try Box(), i = try Image(b, "moves", "APFS", megabytes: 40), other = b.folder("mounted elsewhere")
        defer { i.pull(); i.pull(other) }
        let r = try Repository.create(in: i.mount, password: word, rounds: few), spot = Spot(path: r.place.path)
        #expect(spot.volume != nil && spot.inside == "Novrin Backup")
        i.pull()
        #expect(throws: Trouble.gone) { try spot.open(r.id) }
        try i.connect(at: other)
        #expect(try spot.open(r.id).path == other + "/Novrin Backup")
        i.pull(other)
    }

    /// Another disk inside a picked folder is not saved, but named. Names that differ in capitals come back under two names.
    @Test func capitalsAndDisksInside() throws {
        let b = try Box(), i = try Image(b, "caps", "Case-sensitive APFS", megabytes: 40)
        defer { i.pull() }
        for (n, t) in [("Note", "1"), ("note", "2")] { try Data(t.utf8).write(to: URL(fileURLWithPath: i.mount + "/" + n)) }
        let r = try b.make(), s = try b.save(r, [i.mount]).state, back = try b.bring(r, s, to: "x")
        #expect(back.isWhole && back.renamed.count == 1)
        #expect(Set(["Note", "note (2)"].compactMap { b.read("x/mount caps/" + $0) }) == [Data("1".utf8), Data("2".utf8)])
        b.write("Outer/o", "o")
        i.pull()
        let inner = b.folder("Outer/inner")
        try i.connect(at: inner)
        defer { i.pull(inner) }
        let t = try b.save(r, [b.path("Outer")]).state
        #expect(t.notes.map(\.reason) == [.otherDisk] && t.files == 1)
    }
    /// Onto a disk that knows neither permissions nor all names.
    @Test func backOntoAPlainDisk() throws {
        let b = try Box(), i = try Image(b, "fat", "ExFAT", megabytes: 40)
        defer { i.pull() }
        grow(b.path("D"), 77, files: 30, big: false)
        let r = try b.make(), s = try b.save(r, [b.path("D")]).state, back = try Restore.run(r, [.init(s.folders[0].entry, path: "D")], to: i.mount, discard: { _ in })
        #expect(back.files + back.failedCount == Int(s.files) && back.files > 20, "\(back.words) \(back.failed)")
    }
}
