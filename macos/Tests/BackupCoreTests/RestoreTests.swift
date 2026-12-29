@testable import BackupCore
import Foundation
import Testing

@Suite struct RestoreTests {
    @Test func nothingIsWrittenOver() throws {
        let b = try Box(), r = try b.make()
        b.write("D/a.txt", "saved"); b.write("D/s/x", "x")
        try FileManager.default.createSymbolicLink(atPath: b.path("D/l"), withDestinationPath: "a.txt")
        let s = try b.save(r, [b.path("D")]).state, all = try Browse.list(r, s.folders[0].entry), items = all.map { Restore.Item($0, path: "/" + $0.title) }
        func fill() { try? FileManager.default.removeItem(atPath: b.path("to")); b.write("to/a.txt", "mine"); b.write("to/s/x", "mine"); b.write("to/l", "mine") }
        func names(_ p: String = "to") -> Set<String> { Set(try! FileManager.default.contentsOfDirectory(atPath: b.path(p))) }
        fill()
        #expect(Set(Restore.taken(items, in: b.path("to")).map { "\($0.name) \($0.isFile)" }) == ["a.txt true", "s false", "l true"])
        var result = try Restore.run(r, items, to: b.path("to"), clash: .keepBoth, discard: { _ in Issue.record("no") })
        #expect(names() == ["a.txt", "a (restored).txt", "s", "s (restored)", "l", "l (restored)"] && b.read("to/a.txt") == Data("mine".utf8) && b.read("to/a (restored).txt") == Data("saved".utf8) && b.read("to/s/x") == Data("mine".utf8))
        #expect(result.renamed.count == 3)
        _ = try Restore.run(r, items, to: b.path("to"), clash: .keepBoth, discard: { _ in Issue.record("no") })
        #expect(names().contains("a (restored 2).txt"))
        fill()
        result = try Restore.run(r, items, to: b.path("to"), clash: .leave, discard: { _ in Issue.record("no") })
        #expect(result.left == 3 && result.files == 0 && names() == ["a.txt", "s", "l"] && b.read("to/a.txt") == Data("mine".utf8))
        // Replacing: only a file, and only when the old one could be put aside
        fill()
        result = try Restore.run(r, items, to: b.path("to"), clash: .replace, discard: { _ in throw Trouble.gone })
        #expect(b.read("to/a.txt") == Data("mine".utf8) && result.failed.map(\.path) == ["/a.txt"] && names() == ["a.txt", "s", "s (restored)", "l", "l (restored)"])
        fill()
        b.folder("trash")
        result = try Restore.run(r, items, to: b.path("to"), clash: .replace, discard: { try FileManager.default.moveItem(at: $0, to: URL(fileURLWithPath: b.path("trash/" + $0.lastPathComponent))) })
        #expect(b.read("to/a.txt") == Data("saved".utf8) && b.read("trash/a.txt") == Data("mine".utf8) && names().contains("s (restored)") && b.read("to/s/x") == Data("mine".utf8))
        #expect(!names().contains { $0.hasPrefix(".novrin") })
    }
    /// Between the choice to replace and the end of the reading another file came: it is not the one the user gave up.
    @Test func whatCameMeanwhileIsNotReplaced() throws {
        let b = try Box(), r = try b.make()
        b.write("D/a", Data(repeating: 7, count: 3 << 20))
        let s = try b.save(r, [b.path("D")]).state, items = try Browse.list(r, s.folders[0].entry).map { Restore.Item($0, path: $0.title) }
        b.write("to/a", "old")
        final class Count: @unchecked Sendable { var n = 0 }
        let c = Count(), to = b.path("to/a")
        let back = try Restore.run(r, items, to: b.path("to"), clash: .replace, discard: { _ in Issue.record("no") }, watch: Watch(isStopped: { c.n += 1; if c.n == 3 { try! FileManager.default.removeItem(atPath: to); try! Data("came meanwhile".utf8).write(to: URL(fileURLWithPath: to)) }; return false }))
        #expect(back.isWhole && b.read("to/a") == Data("came meanwhile".utf8) && b.read("to/a (restored)")?.count == 3 << 20)
    }
    @Test func largeAttributesOfLinks() throws {
        let b = try Box(), r = try b.make()
        b.folder("D")
        try FileManager.default.createSymbolicLink(atPath: b.path("D/l"), withDestinationPath: "nowhere")
        let v = Data(repeating: 9, count: 20_000)
        #expect(v.withUnsafeBytes { setxattr(b.path("D/l"), "org.novrin.test", $0.baseAddress, v.count, 0, XATTR_NOFOLLOW) } == 0)
        let s = try b.save(r, [b.path("D")]).state
        #expect(try b.bring(r, s, to: "x").partlyCount == 0)
        #expect(describe(b.path("x/D")) == describe(b.path("D")))
    }
    @Test func neverIntoTheBackup() throws {
        let b = try Box(), r = try b.make()
        b.write("D/a", "a")
        let s = try b.save(r, [b.path("D")]).state
        for p in ["", "/packs", "/states"] { #expect(throws: Trouble.self) { try Restore.run(r, [.init(s.folders[0].entry, path: "")], to: r.place.path + p) } }
    }
    @Test func aNameTakenAtTheLastMoment() {
        let b = try! Box()
        b.write("x/a", "a"); b.write("x/b", "b")
        let fd = open(b.path("x"), O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        #expect(Restore.move(Data("a".utf8), Data("b".utf8), fd) == EEXIST && b.read("x/b") == Data("b".utf8) && b.read("x/a") == Data("a".utf8))
        #expect(Restore.other(Data(".zshrc".utf8), 1, "restored") == Data(".zshrc (restored)".utf8))
        #expect(Restore.other(Data("a.tar.gz".utf8), 2, "restored") == Data("a.tar (restored 2).gz".utf8))
    }
    @Test func stoppingLeavesNoHalves() throws {
        let b = try Box(), r = try b.make()
        for n in 0..<8 { b.write("D/f\(n)", Data(repeating: UInt8(n), count: 3 << 20)) }
        let s = try b.save(r, [b.path("D")]).state
        final class Count: @unchecked Sendable { var n = 0 }
        let c = Count(), back = try Restore.run(r, [.init(s.folders[0].entry, path: "D")], to: b.folder("x"), watch: Watch(isStopped: { c.n += 1; return c.n > 14 }))
        #expect(back.isStopped && !back.isWhole && back.words.contains("Stopped"))
        for f in try FileManager.default.contentsOfDirectory(atPath: b.path("x/D")) { #expect(b.read("x/D/" + f) == b.read("D/" + f)) }
    }
    @Test func searching() throws {
        let b = try Box(), r = try b.make()
        b.write("D/Rechnung März.pdf", "1"); b.write("D/s/rechnung alt.txt", "2")
        try b.save(r, [b.path("D")])
        try FileManager.default.removeItem(atPath: b.path("D/s/rechnung alt.txt")); b.write("D/Rechnung März.pdf", "new")
        try b.save(r, [b.path("D")])
        #expect(try Browse.search(r, "RECHNUNG", in: [r.states[0]]).hits.map(\.path) == [b.path("D/Rechnung März.pdf")])
        let all = try Browse.search(r, "rechnung", in: r.states).hits
        #expect(Set(all.map { "\(($0.path as NSString).lastPathComponent) \($0.state == r.states[0].name)" }) == ["Rechnung März.pdf true", "rechnung alt.txt false"])
        #expect(try Browse.search(r, "marz rech", in: r.states).hits.count == 1)
        #expect(try Browse.search(r, " ", in: r.states).hits.isEmpty)
    }
}
