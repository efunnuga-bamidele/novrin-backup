@testable import BackupCore
import CryptoKit
import Foundation
import Testing

@Suite struct RoundTests {
    @Test(arguments: [1, 2, 3, 4, 5, 6] as [UInt64]) func treesComeBackAsTheyWere(_ seed: UInt64) throws {
        let b = try Box(), a = b.path("A tree"), c = b.path("Other")
        grow(a, seed)
        grow(c, seed + 100, files: 15, big: false)
        let before = describe(a), beforeC = describe(c)
        let r = try b.make(), s = try b.save(r, [a, c]).state
        #expect(s.notes.isEmpty, "\(s.notes)")
        #expect(describe(a) == before, "the originals are not changed")
        // By another opening, as after a new start
        let again = try b.open(r), result = try b.bring(again, try #require(again.states.first), to: "back")
        #expect(result.isWhole && result.partly.isEmpty && result.renamed.isEmpty, "\(result)")
        #expect(describe(b.path("back/A tree")) == before)
        #expect(describe(b.path("back/Other")) == beforeC)
        #expect(try Check.everything(again).isGood)
        #expect(describe(a) == before)
    }

    @Test func unchangedContentIsStoredOnce() throws {
        let b = try Box()
        var d = Dice(7)
        let big = d.data(5 << 20 + 123)
        b.write("Docs/big", big)
        b.write("Docs/copy of big", big)
        b.write("Docs/sub/small", "hello")
        let r = try b.make(), one = try b.save(r, [b.path("Docs")]).state
        #expect(one.added < UInt64(big.count) + 10_000 && one.bytes == UInt64(big.count * 2 + 5))
        let packs = r.packs.count, two = try b.save(r, [b.path("Docs")]).state
        #expect(two.added == 0 && r.packs.count == packs && r.states.count == 2)
        // One changed block of the file is one new block
        let h = FileHandle(forWritingAtPath: b.path("Docs/big"))!
        try h.seek(toOffset: 2 << 20); try h.write(contentsOf: Data("changed".utf8)); try h.close()
        let three = try b.save(r, [b.path("Docs")]).state
        #expect(three.added > 1 << 20 && three.added < 1 << 20 + 10_000)
        _ = try b.bring(r, one, to: "one")
        _ = try b.bring(r, three, to: "three")
        #expect(b.read("one/Docs/big") == big && b.read("three/Docs/big") == b.read("Docs/big") && b.read("three/Docs/big") != big)
    }

    /// Time and size as before, but written to: seen by the time of the property change.
    @Test func changesWithAnOldDateAreSeen() throws {
        let b = try Box()
        b.write("D/f", "first")
        let r = try b.make()
        try b.save(r, [b.path("D")])
        b.write("D/f", "other")
        let s = try b.save(r, [b.path("D")]).state
        _ = try b.bring(r, s, to: "x")
        #expect(b.read("x/D/f") == Data("other".utf8))
    }

    @Test func nameForNameChanges() throws {
        let b = try Box()
        b.write("D/a", "a"); b.write("D/gone", "g"); b.write("D/becomes a folder", "x"); b.write("D/folder/in", "i")
        let r = try b.make(), one = try b.save(r, [b.path("D")]).state
        try FileManager.default.removeItem(atPath: b.path("D/gone"))
        try FileManager.default.removeItem(atPath: b.path("D/becomes a folder"))
        b.write("D/becomes a folder/y", "y")
        try FileManager.default.removeItem(atPath: b.path("D/folder"))
        b.write("D/folder", "now a file")
        let now = describe(b.path("D")), two = try b.save(r, [b.path("D")]).state
        _ = try b.bring(r, two, to: "2")
        _ = try b.bring(r, one, to: "1")
        #expect(describe(b.path("2/D")) == now)
        #expect(b.read("1/D/gone") == Data("g".utf8) && b.read("1/D/folder/in") == Data("i".utf8))
    }

    @Test func whatIsNotSavedIsNamed() throws {
        let b = try Box()
        b.write("D/fine", "fine"); b.write("D/secret", "s"); b.write("D/closed/in", "i"); b.write("D/left out/x", "x"); b.write("D/left.txt", "x"); b.write("D/.Trashes/t", "t")
        chmod(b.path("D/secret"), 0); chmod(b.path("D/closed"), 0)
        mkfifo(b.path("D/pipe"), 0o600)
        let r = try b.make(), s = try b.save(r, [b.path("D"), b.path("not there")], leaveOut: [b.path("D/left out"), b.path("D/left.txt")]).state
        #expect(Set(s.notes.map { "\($0.path.dropFirst(b.root.count)) \($0.reason)" }) == ["/D/secret notAllowed", "/D/closed notAllowed", "/D/pipe special", "/not there noFolder"])
        #expect(s.noteCount == 4 && s.files == 1 && s.folders.count == 1)
        #expect(throws: Trouble.noFolder) { try b.save(r, [b.path("not there")]) }
        #expect(r.states.count == 1)
    }

    /// The place of the backup may lie in a picked folder; it is not saved into itself.
    @Test func theBackupIsNotInItself() throws {
        let b = try Box()
        b.write("disk/mine.txt", "mine")
        let r = try b.make(), s = try b.save(r, [b.disk]).state
        #expect(s.files == 1 && s.notes.isEmpty)
        #expect(try Browse.list(r, s.folders[0].entry).map(\.title) == ["mine.txt"])
    }

    @Test func aFileThatChangesWhileItIsRead() throws {
        let b = try Box()
        b.write("D/calm", "calm"); b.write("D/log", "start"); b.write("D/once", "0")
        let r = try b.make(), l = try Lock(r.place, owner: "me")
        var turns = 0, once = 0
        let s = try Backup.run(r, folders: [b.path("D")], lock: l) { p in
            if p.hasSuffix("/log") { turns += 1; b.write("D/log", "start" + String(repeating: "x", count: turns), old: false) }
            if p.hasSuffix("/once"), once == 0 { once = 1; b.write("D/once", "1", old: false) }
        }.state
        #expect(turns == 3 && s.notes.map(\.reason) == [.changing] && s.notes[0].path.hasSuffix("/log"))
        let log = try #require(try Browse.list(r, s.folders[0].entry).first { $0.title == "log" })
        #expect(log.marks.contains(.mixed))
        _ = try b.bring(r, s, to: "x")
        #expect(b.read("x/D/once") == Data("1".utf8), "read again until it is calm")
        // A marked file is never taken as unchanged
        #expect(try b.save(r, [b.path("D")]).state.notes.isEmpty)
    }

    @Test func aShrinkingFileKeepsItsTrueSize() throws {
        let b = try Box()
        b.write("D/f", Data(repeating: 7, count: 3 << 20))
        let r = try b.make(), l = try Lock(r.place, owner: "me")
        let s = try Backup.run(r, folders: [b.path("D")], lock: l) { _ in truncate(b.path("D/f"), 5) }.state
        _ = try b.bring(r, s, to: "x")
        #expect(b.read("x/D/f") == Data(repeating: 7, count: 5))
        #expect(try Check.everything(r).isGood)
    }

    @Test func aFolderThatGoesAwayIsNotSavedAsEmpty() throws {
        let b = try Box()
        b.write("Keep/k", "k"); b.write("Away/a", "a"); b.write("Away/b", "b")
        let r = try b.make(), l = try Lock(r.place, owner: "me")
        let s = try Backup.run(r, folders: [b.path("Away"), b.path("Keep")], lock: l) { p in if p.hasSuffix("/a") { rename(b.path("Away"), b.path("Moved")) } }.state
        #expect(s.folders.map(\.path) == [b.path("Keep")] && s.notes.map(\.reason) == [.noFolder] && s.files == 1)
    }

    @Test func manyNames() throws {
        let b = try Box()
        for n in 0..<6_000 { b.write("D/many/f\(n)", "\(n)", old: false) }
        let before = describe(b.path("D")), r = try b.make(), s = try b.save(r, [b.path("D")]).state
        #expect(s.files == 6_000)
        _ = try b.bring(r, s, to: "x")
        #expect(describe(b.path("x/D")) == before)
    }

    /// Deeper than a path can be long. What is too deep even for the app is named.
    @Test func veryDeepFolders() async throws {
        try await apart {
            let b = try Box()
            b.folder("D")
            var fd = Darwin.open(b.path("D"), O_RDONLY | O_DIRECTORY)
            for n in 0..<1_005 {
                mkdirat(fd, "deep", 0o755)
                let next = openat(fd, "deep", O_RDONLY | O_DIRECTORY), f = openat(next, "f", O_WRONLY | O_CREAT, 0o600)
                withUnsafeBytes(of: n) { _ = Darwin.write(f, $0.baseAddress, $0.count) }
                close(f); close(fd)
                fd = next
            }
            close(fd)
            let r = try b.make(), s = try b.save(r, [b.path("D")]).state
            #expect(s.files == 999 && s.notes.map(\.words) == ["Too many folders inside each other"], "\(s.files) \(s.notes.count)")
            let back = try b.bring(r, s, to: "x")
            #expect(back.files == 999 && back.isWhole)
            #expect(try Check.everything(r).isGood)
            var e = s.folders[0].entry, n = 0
            while let next = try Browse.list(r, e).first(where: { $0.kind == .folder }) { e = next; n += 1 }
            #expect(n == 999)
            // The system's own way of deleting cannot go this deep in one step
            _ = run("/bin/rm", ["-rf", b.root])
        }
    }

    @Test func sparseFilesStaySmall() throws {
        let b = try Box()
        b.write("D/x", "", old: false)
        let h = FileHandle(forWritingAtPath: b.path("D/x"))!
        try h.seek(toOffset: 40 << 20); try h.write(contentsOf: Data("end".utf8)); try h.close()
        let r = try b.make(), s = try b.save(r, [b.path("D")]).state
        #expect(s.added < 3 << 20)
        _ = try b.bring(r, s, to: "y")
        #expect(b.read("y/D/x") == b.read("D/x"))
        var a = stat()
        lstat(b.path("y/D/x"), &a)
        #expect(a.st_blocks * 512 < 5 << 20)
    }

    @Test func theCacheIsOnlyAShortCut() throws {
        let b = try Box()
        grow(b.path("D"), 9, files: 20, big: false)
        let r = try b.make(cache: true)
        try b.save(r, [b.path("D")])
        try r.saveCache()
        let quick = try b.open(r, cache: true)
        #expect(quick.packs.count == r.packs.count)
        try Data("rubbish".utf8).write(to: URL(fileURLWithPath: b.path("cache")))
        #expect(try Check.everything(try b.open(r, cache: true)).isGood)
        // A pack that went away is not believed to be there
        try r.saveCache()
        let gone = try #require(r.packs.keys.first)
        try FileManager.default.removeItem(atPath: r.place.path + "/" + Place.pack(gone))
        #expect(try b.open(r, cache: true).packs[gone] == nil)
    }
}
