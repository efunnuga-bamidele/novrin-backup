@testable import BackupCore
import Foundation
import Testing

/// Only on request: `BACKUP_SPEED=<folder with invented files> swift test --filter SpeedTests`.
@Suite struct SpeedTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BACKUP_SPEED"] != nil)) func howFast() throws {
        let b = try Box(), r = try b.make(), src = realPath(ProcessInfo.processInfo.environment["BACKUP_SPEED"]!)!
        func time(_ what: String, _ body: () throws -> Void) rethrows { let t = Date.now; try body(); print(what, String(format: "%.2f s", Date.now.timeIntervalSince(t))) }
        var s = Snapshot()
        try time("first") { s = try b.save(r, [src]).state }
        try time("again, unchanged") { s = try b.save(r, [src]).state }
        try time("thinning") { _ = try Thinning.run(r, Rule(), lock: try Lock(r.place, owner: "me")) }
        try time("test everything") { let x = try Check.everything(r); #expect(x.isGood) }
        try time("test a sample") { let x = try Check.sample(r); #expect(x.isGood) }
        try time("search") { _ = try Browse.search(r, "f99", in: r.states) }
        try time("bring back") { let x = try b.bring(r, s, to: "x"); #expect(x.isWhole) }
    }
}
