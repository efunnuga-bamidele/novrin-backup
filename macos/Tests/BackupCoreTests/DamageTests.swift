@testable import BackupCore
import Foundation
import Testing

@Suite struct DamageTests {
    static func flip(_ file: String, _ at: Int, _ bit: UInt8 = 1) {
        let fd = Darwin.open(file, O_RDWR)
        var x: UInt8 = 0
        pread(fd, &x, 1, off_t(at)); x ^= bit; pwrite(fd, &x, 1, off_t(at)); close(fd)
    }
    @Test func everyDamagedByteIsNoticed() throws {
        let b = try Box()
        b.write("D/one.txt", "the first file"); b.write("D/sub/two.txt", "another one"); b.write("D/empty", "")
        try FileManager.default.createSymbolicLink(atPath: b.path("D/link"), withDestinationPath: "one.txt")
        let r = try b.make(), s = try b.save(r, [b.path("D")]).state
        var tried = 0
        for f in b.files(r) where f != "READ ME.txt" {
            let p = r.place.path + "/" + f, size = FileManager.default.contents(atPath: p)!.count
            #expect(size < 4_000)
            for n in 0..<size {
                Self.flip(p, n, UInt8(1 << (n % 8)))
                tried += 1
                let q = try Repository.open(try Place(r.place.path), password: word), t = try Check.everything(q)
                if t.isGood { Issue.record("byte \(n) of \(f) was not noticed") }
                // What is brought back is right or is not brought back
                if n % 11 == 0, let s = q.states.first {
                    let to = "back \(tried)", back = try b.bring(q, s, to: to)
                    for (x, y) in [("one.txt", "the first file"), ("sub/two.txt", "another one")] { if let d = b.read("\(to)/D/\(x)") { #expect(d == Data(y.utf8)) } else { #expect(!back.isWhole) } }
                    if !back.isWhole { #expect(t.affectedCount > 0) }
                }
                Self.flip(p, n, UInt8(1 << (n % 8)))
            }
            // One byte less, one more
            let whole = FileManager.default.contents(atPath: p)!
            for d in [whole.dropLast(), whole + [0]] { try d.write(to: URL(fileURLWithPath: p)); #expect(try !Check.everything(try Repository.open(try Place(r.place.path), password: word)).isGood, "\(f)") }
            try whole.write(to: URL(fileURLWithPath: p))
        }
        #expect(tried > 1_000)
        #expect(try Check.everything(try b.open(r)).isGood)
        #expect(s.files == 4)
    }

    @Test func damageIsNamedAndMended() throws {
        let b = try Box()
        var d = Dice(3)
        for n in 0..<6 { b.write("D/f\(n)", d.data(400_000 + n)) }
        let r = try b.make()
        r.packSize = 300_000
        try b.save(r, [b.path("D")])
        try b.save(r, [b.path("D")])
        // The block of f3 is damaged in the middle
        let e = try #require(try Browse.list(r, r.states[0].folders[0].entry).first { $0.title == "f3" })
        let pack = try #require(r.packs.first { $0.value.items.contains { $0.id == e.content[0] } }?.key)
        Self.flip(r.place.path + "/" + Place.pack(pack), 100_000)
        let q = try b.open(r), t = try Check.everything(q)
        #expect(t.affected.map(\.path) == [b.path("D/f3")] && t.affected[0].states.count == 2 && t.affectedCount == 1)
        #expect(t.words.contains("1 file cannot be brought back whole"))
        let back = try b.bring(q, q.states[0], to: "x")
        #expect(back.files == 5 && back.failed.map(\.path) == [b.path("D/f3")] && b.read("x/D/f3") == nil)
        #expect(FileManager.default.subpaths(atPath: b.path("x"))!.allSatisfy { !$0.contains(".novrin-restore") })
        // The file is still on the Mac: the next backup saves its content again, and the old states are whole too
        try b.save(q, [b.path("D")])
        #expect(try Check.known(q).1 == 0)
        for s in q.states { #expect(try b.bring(q, s, to: s.name).isWhole); #expect(b.read(s.name + "/D/f3") == b.read("D/f3")) }
        // Thinning does not take the only whole one
        let l = try Lock(q.place, owner: "me")
        _ = try Thinning.run(q, Rule(hours: 0, days: 0, weeks: 0, months: 0), lock: l)
        #expect(try b.bring(try b.open(r), q.states[0], to: "after").isWhole)
    }

    @Test func aMissingPackIsNamed() throws {
        let b = try Box()
        b.write("D/a", "aaa"); b.write("D/sub/b", "bbb")
        let r = try b.make()
        try b.save(r, [b.path("D")])
        let contents = try #require(r.packs.first { $0.value.kind == 1 }?.key), listings = try #require(r.packs.first { $0.value.kind == 2 }?.key)
        try FileManager.default.removeItem(atPath: r.place.path + "/" + Place.pack(contents))
        #expect(try Check.everything(try b.open(r)).affected.map(\.path) == [b.path("D/a"), b.path("D/sub/b")])
        try FileManager.default.removeItem(atPath: r.place.path + "/" + Place.pack(listings))
        #expect(try Check.everything(try b.open(r)).affected.map(\.path) == [b.path("D")])
        #expect(try b.bring(try b.open(r), r.states[0], to: "x").failedCount == 1)
        // The next backup is whole again, and with it the content of the old state. The old listing is only there again if it comes out
        // the same to the last byte; later it does not, because the files no longer count as just changed. That goes by whole seconds, so it
        // can take up to four
        Thread.sleep(forTimeInterval: 4.2)
        try b.save(try b.open(r), [b.path("D")])
        let q = try b.open(r), t = try Check.everything(q)
        #expect(t.affected.map(\.path) == [b.path("D")] && t.affected[0].states == [q.states[1].started], "\(t)")
        #expect(try b.bring(q, q.states[0], to: "new").isWhole && b.read("new/D/sub/b") == Data("bbb".utf8))
        #expect(try b.bring(q, q.states[1], to: "old").failedCount == 1)
    }
    /// Content that is lost but still on the Mac comes back for the old states too, however much later.
    @Test func lostContentIsMadeGood() throws {
        let b = try Box(), r = try b.make()
        b.write("D/a", "aaa"); b.write("D/sub/b", "bbb")
        try b.save(r, [b.path("D")])
        try FileManager.default.removeItem(atPath: r.place.path + "/" + Place.pack(try #require(r.packs.first { $0.value.kind == 1 }?.key)))
        Thread.sleep(forTimeInterval: 3)
        try b.save(try b.open(r), [b.path("D")])
        let q = try b.open(r), t = try Check.everything(q)
        #expect(t.isGood, "\(t)")
        for s in q.states { #expect(try b.bring(q, s, to: s.name).isWhole) }
    }

    @Test func theSampleFindsDamageAndDifferences() throws {
        let b = try Box()
        b.write("D/a", "aaa"); b.write("D/b", "bbb")
        let r = try b.make(), one = try b.save(r, [b.path("D")]), t = try Check.sample(r, after: one)
        #expect(t.isGood && t.files == 2 && t.withOriginal == 2 && t.ofFiles == 2 && t.words.contains("All were compared with the files on this Mac"), "\(t)")
        b.write("D/a", "changed since")
        let u = try Check.sample(r, after: one)
        #expect(u.isGood && u.files == 2 && u.withOriginal == 1 && u.words.contains("fingerprint"))
        let p = try #require(r.packs.first { $0.value.kind == 1 }?.key)
        Self.flip(r.place.path + "/" + Place.pack(p), 41)
        let v = try Check.sample(try b.open(r), after: one)
        #expect(v.affectedCount == 1 && !v.isGood)
        #expect(!v.words.contains("No damage"))
    }

    @Test func passwordsAndCodes() throws {
        let b = try Box(), r = try Repository.create(in: b.disk, password: "Grüße 日本 🗝", rounds: few)
        b.write("D/a", "a")
        try b.save(r, [b.path("D")])
        func open(_ p: String) throws -> Repository { try Repository.open(try Place(r.place.path), password: p) }
        #expect(throws: Trouble.wrongPassword) { try open("Grüsse 日本 🗝") }
        #expect(throws: Trouble.wrongPassword) { try open("") }
        #expect(throws: Trouble.wrongPassword) { try open("Grüße 日本 🗝 ") }
        // ü as two signs is the same password
        _ = try open("Gru\u{308}ße 日本 🗝")
        #expect(try r.hasCode() == false)
        let code = try r.makeCode(rounds: few)
        #expect(code.count == 44); #expect(try r.hasCode())
        func byCode(_ c: String) throws -> Repository { try Repository.open(try Place(r.place.path), code: c) }
        try byCode(code.lowercased().replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "l").replacingOccurrences(of: "-", with: " ")).refresh()
        var wrong = Array(code)
        wrong[5] = wrong[5] == "A" ? "B" : "A"
        #expect(throws: Trouble.wrongCode) { try byCode(String(wrong)) }
        #expect(throws: Trouble.wrongPassword) { try open(code) }
        // A forgotten password is replaced with the code; the old sheet stops working with a new one
        try r.change(from: .code(code), to: "a new password", rounds: few)
        #expect(throws: Trouble.wrongPassword) { try open("Grüße 日本 🗝") }
        #expect(throws: Trouble.wrongPassword) { try r.change(from: .password("not it"), to: "x", rounds: few) }
        let two = try r.makeCode(rounds: few)
        try r.confirm(code: two)
        #expect(throws: Trouble.wrongCode) { try byCode(code) }
        let q = try byCode(two)
        try q.refresh()
        #expect(try b.bring(q, q.states[0], to: "x").isWhole)
        try open("a new password").refresh()
    }

    /// Wherever it breaks off, and after the next backup has mended the copies: what the user was told is what opens the backup.
    @Test func aChangeOfThePasswordCanBreakOff() throws {
        let b = try Box(), r = try b.make()
        func opens(_ p: String) -> Bool { (try? Repository.open(try Place(r.place.path), password: p)) != nil }
        var now = word, failed = 0, half = 0
        for n in 1...24 {
            var k = 0, isOldGone: Bool?
            r.place.before = { _ in k += 1; if k >= n { throw Trouble.gone } }
            isOldGone = try? r.change(from: .password(now), to: "other \(n)", rounds: few)
            r.place.before = nil
            for turn in 0..<2 {
                if let isOldGone { #expect(opens("other \(n)"), "at \(n) \(turn)"); if isOldGone { #expect(!opens(now)) } } else { #expect(opens(now), "at \(n) \(turn): it failed, so the old one must work") }
                try r.mendKeys()
            }
            if isOldGone == nil { failed += 1 } else { if isOldGone == false { half += 1 }; now = "other \(n)" }
            // Nothing is left over once it goes through
            #expect(try r.change(from: .password(now), to: word, rounds: few))
            #expect(opens(word) && (now == word || !opens(now)) && !opens("other \(n)"))
            now = word
        }
        #expect(failed > 4 && half > 2 && failed + half < 24)
    }
    @Test func theOldSheetWorksUntilTheNewOneIsKept() throws {
        let b = try Box(), r = try b.make(), old = try r.makeCode(rounds: few)
        try r.confirm(code: old)
        func opens(_ c: String) -> Bool { (try? Repository.open(try Place(r.place.path), code: c)) != nil }
        var failed = 0
        for n in 1...14 {
            var k = 0
            r.place.before = { _ in k += 1; if k >= n { throw Trouble.gone } }
            if (try? r.makeCode(rounds: few)) == nil { failed += 1 }
            r.place.before = nil
            #expect(opens(old), "at \(n)")
            try r.mendKeys()
            #expect(opens(old), "at \(n), mended")
        }
        #expect((5...13).contains(failed))
        #expect(try KeyFile(try r.place.read("keys")).slots.count > 9, "none is dropped")
        // Shown, but the app ended before “Done”: both work
        let new = try r.makeCode(rounds: few)
        #expect(opens(old) && opens(new))
        #expect(throws: Trouble.wrongCode) { try r.confirm(code: "ABCD") }
        for n in 1...6 {
            var k = 0
            r.place.before = { _ in k += 1; if k >= n { throw Trouble.gone } }
            _ = try? r.confirm(code: new)
            r.place.before = nil
            #expect(opens(new), "at \(n)")
        }
        try r.confirm(code: new)
        #expect(opens(new) && !opens(old))
        #expect(try KeyFile(try r.place.read("keys")).slots.count == 2)
        #expect((try? Repository.open(r.place, password: word)) != nil)
    }

    /// A bad cable: what was marked as damaged reads well later.
    @Test func damageThatGoesAway() throws {
        let b = try Box()
        var d = Dice(8)
        b.write("D/a", d.data(300_000)); b.write("D/b", d.data(300_000))
        let r = try b.make(cache: true)
        try b.save(r, [b.path("D")])
        let p = r.place.path + "/" + Place.pack(try #require(r.packs.first { $0.value.kind == 1 }?.key))
        Self.flip(p, 100_000)
        let q = try b.open(r, cache: true), t = try Check.everything(q)
        #expect(t.affectedCount == 1 && t.spots == 1)
        try q.saveCache()
        Self.flip(p, 100_000)
        let x = try b.open(r, cache: true)
        #expect(try Check.known(x).1 == 1, "still marked")
        #expect(try b.bring(x, x.states[0], to: "x").isWhole)
        #expect(b.read("x/D/a") == b.read("D/a") && b.read("x/D/b") == b.read("D/b"))
        let y = try b.open(r, cache: true)
        #expect(try Check.everything(y).isGood)
        #expect(try Check.known(y).1 == 0)
    }
    /// Damage that no file needs any more is damage all the same.
    @Test func damageNoFileNeeds() throws {
        let b = try Box(), r = try b.make()
        b.write("D/a", "aaa")
        try b.save(r, [b.path("D")])
        let p = r.place.path + "/" + Place.pack(try #require(r.packs.first { $0.value.kind == 1 }?.key))
        Self.flip(p, 45)
        let q = try b.open(r)
        #expect(try Check.everything(q).affectedCount == 1)
        // The next backup stores the block again; the bad place stays
        try b.save(q, [b.path("D")])
        let t = try Check.everything(try b.open(r))
        #expect(t.affectedCount == 0 && t.spots == 1 && !t.isGood && !t.words.contains("No damage") && t.words.contains("1 damaged place was found. No file is lost"), "\(t.words)")
    }

    @Test func aRealPasswordTakesTime() throws {
        let b = try Box(), r = try Repository.create(in: b.disk, password: word)
        #expect(try KeyFile(try r.place.read("keys")).slots[0].rounds == 1_000_000)
        #expect(throws: Trouble.wrongPassword) { try Repository.open(r.place, password: "no") }
    }

    @Test func strangeFolders() throws {
        let b = try Box()
        b.folder("disk/Novrin Backup")
        #expect(throws: Trouble.notABackup) { try Repository.open(try Place(b.path("disk/Novrin Backup")), password: word) }
        let r = try b.make()
        #expect(r.place.path.hasSuffix("/Novrin Backup 2"))
        // A newer format, whole
        var k = try r.place.read("keys").dropLast(32)
        k[7] = UInt8(ascii: "2")
        let d = Data(k) + Data(CryptoHash.sha(Data(k)))
        for n in ["keys", "keys-copy"] { try d.write(to: URL(fileURLWithPath: r.place.path + "/" + n)) }
        #expect(throws: Trouble.newerFormat) { try Repository.open(r.place, password: word) }
        // Foreign files stay, whatever they are called
        let q = try Repository.create(in: b.disk, password: word, rounds: few), other = q.place.path + "/packs/ab"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        let names = ["mine.pack", String(repeating: "a", count: 64) + ".pack", "ab" + String(repeating: "0", count: 62) + ".pack", "notes.part", ".DS_Store"]
        for n in names { try Data("mine".utf8).write(to: URL(fileURLWithPath: other + "/" + n)) }
        try Data("mine".utf8).write(to: URL(fileURLWithPath: q.place.path + "/states/my state"))
        b.write("D/a", "a")
        try q.refresh()
        try b.save(q, [b.path("D")])
        let l = try Lock(q.place, owner: "me")
        _ = try Thinning.run(q, Rule(hours: 0, days: 0, weeks: 0, months: 0), lock: l)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: other)).isSuperset(of: names))
        #expect(FileManager.default.fileExists(atPath: q.place.path + "/states/my state"))
        for n in ["READ ME.txt", "keys", "../x", "packs/ab/x.pack", "states/../keys", "packs/cd/ab" + String(repeating: "0", count: 62) + ".pack", "", "packs", "packs/ab/AB" + String(repeating: "0", count: 62) + ".pack"] { #expect(!Place.isOurs(n), "\(n)") }
    }
    /// A listing with a name that leads elsewhere is refused.
    @Test func namesThatLeadElsewhere() throws {
        for n in ["..", ".", "", "a/b", "/etc", "a\u{0}b"] { #expect(throws: Reader.Short.self, "\(n)") { try Listing.decode(Listing.encode([Entry(kind: .file, name: Data(n.utf8))])) } }
        var d = Dice(1)
        let good = Listing.encode([Entry(kind: .file, name: Data("a".utf8)), Entry(kind: .link, name: Data("b".utf8))])
        #expect(try Listing.decode(good).count == 2)
        for _ in 0..<20_000 { var x = good; x[Int.random(in: 0..<x.count, using: &d)] = UInt8.random(in: 0...255, using: &d); _ = try? Listing.decode(x); _ = try? Snapshot(plain: x, name: "") }
    }
}
import CryptoKit
enum CryptoHash { static func sha(_ d: Data) -> Data { Data(SHA256.hash(data: d)) } }
