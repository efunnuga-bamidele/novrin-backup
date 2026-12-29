@testable import BackupCore
import CryptoKit
import Foundation
import Testing

/// tools/read_backup.py was written from docs/design.md alone, in another language, with its own AES. It must see the same as the app.
@Suite struct ReaderTests {
    static let tool = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../tools/read_backup.py").standardizedFileURL.path
    func read(_ a: [String], _ word: String = word) -> (status: Int32, reason: Process.TerminationReason, text: String) { run("/usr/bin/python3", ["-I", "-B", Self.tool] + a, ["BACKUP_PASSWORD": word]) }

    @Test(arguments: [31, 32] as [UInt64]) func theSecondReaderSeesTheSame(_ seed: UInt64) async throws {
        try await apart {
            let b = try Box(), a = b.path("Tree"), c = b.path("Zwei")
            grow(a, seed, files: 45, big: seed == 31)
            grow(c, seed + 1, files: 10, big: false)
            chmod(b.path("Zwei"), 0o750)
            let r = try b.make()
            r.packSize = 400_000
            try b.save(r, [c])
            let s = try b.save(r, [a, c, b.path("not there")]).state
            let check = self.read([r.place.path, "--check"])
            #expect(check.status == 0 && check.text.contains("all right"), "\(check.text.prefix(600))")
            #expect(self.read([r.place.path, "--states"]).text.split(separator: "\n").count == 2)
            let out = self.read([r.place.path, "--state", s.name, "--to", b.path("out")])
            #expect(out.status == 0, "\(out.text.prefix(600))")
            // It puts back content, folders, links and permissions
            func plain(_ p: String) -> [String] {
                let e = FileManager.default.enumerator(atPath: p)!.allObjects as! [String]
                return e.map { n in
                    var s = stat(); lstat(p + "/" + n, &s)
                    let d: Data = s.st_mode & S_IFMT == S_IFLNK ? Data((try! FileManager.default.destinationOfSymbolicLink(atPath: p + "/" + n)).utf8) : s.st_mode & S_IFMT == S_IFREG ? FileManager.default.contents(atPath: p + "/" + n)! : Data()
                    return "\(n) \(s.st_mode & S_IFMT == S_IFLNK ? 0 : s.st_mode) \(SHA256.hash(data: d))"
                }.sorted()
            }
            #expect(plain(b.path("out/0")) == plain(a))
            #expect(plain(b.path("out/1")) == plain(c))
            // Every field of every entry
            let d = self.read([r.place.path, "--state", s.name, "--describe"])
            let j = try #require(try JSONSerialization.jsonObject(with: Data(d.text.utf8)) as? [String: Any], "\(d.text.prefix(300))")
            #expect(j["files"] as? UInt64 == s.files && j["bytes"] as? UInt64 == s.bytes && j["added"] as? UInt64 == s.added && (j["notes"] as? [Any])?.count == 1)
            var seen = 0
            func same(_ e: Entry, _ x: [String: Any]) throws {
                seen += 1
                func n(_ k: String) -> UInt64 { (x[k] as? NSNumber)?.uint64Value ?? .max }
                func t(_ k: String) -> [Int64] { (x[k] as? [NSNumber])?.map(\.int64Value) ?? [] }
                func two(_ t: BackupCore.Time) -> [Int64] { [t.seconds, Int64(t.nanos)] }
                #expect(n("mode") == UInt64(e.mode) && n("owner") == UInt64(e.owner) && n("group") == UInt64(e.group) && n("flags") == UInt64(e.flags) && n("number") == e.number && n("size") == e.size && n("marks") == UInt64(e.marks.rawValue))
                #expect(t("changed") == two(e.changed) && t("made") == two(e.made) && t("properties_changed") == two(e.touched))
                #expect(x["name"] as? String == e.name.hex && x["access_list"] as? String == String(decoding: e.access, as: UTF8.self))
                let have = x["attributes"] as? [String: String] ?? [:]
                #expect(have.count == e.attributes.count)
                for a in e.attributes {
                    let v: Data = switch a.value { case .here(let d): d; case .blocks(_, let i): try i.reduce(into: Data()) { $0.append(try r.read($1)) } }
                    let key = have.keys.first { $0 == String(decoding: a.name, as: UTF8.self) || $0 == a.name.hex }
                    #expect(key.flatMap { have[$0] } == Data(SHA256.hash(data: v)).hex)
                }
                if e.kind == .file { #expect(x["sha256"] as? String == Data(SHA256.hash(data: try e.content.reduce(into: Data()) { $0.append(try r.read($1)) })).hex) }
                if e.kind == .link { #expect(x["goes_to"] as? String == e.goesTo.hex) }
                if e.kind == .folder {
                    let l = try r.listing(e), c = x["children"] as? [[String: Any]] ?? []
                    #expect(l.count == c.count)
                    for (p, q) in zip(l, c) { try same(p, q) }
                }
            }
            for (f, x) in zip(s.folders, j["folders"] as? [[String: Any]] ?? []) { try same(f.entry, x) }
            #expect(seen > 60)
        }
    }

    @Test func itKnowsPasswordsCodesAndDamage() throws {
        let b = try Box(), r = try Repository.create(in: b.disk, password: "Grüße 日本", rounds: 2_345)
        b.write("D/a", "a")
        try b.save(r, [b.path("D")])
        #expect(read([r.place.path, "--check"], "Gru\u{308}ße 日本").status == 0)
        #expect(read([r.place.path, "--check"], "wrong").status == 2)
        let code = try r.makeCode(rounds: few)
        #expect(read([r.place.path, "--states", "--recovery"], code.lowercased()).status == 0)
        #expect(read([b.path("D"), "--states"]).status == 2)
        let f = try #require(b.files(r).first { $0.hasSuffix(".pack") })
        DamageTests.flip(r.place.path + "/" + f, 43)
        #expect(read([r.place.path, "--check"], "Grüße 日本").status == 1)
    }
}
