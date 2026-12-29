@testable import BackupCore
import Foundation
import Testing

/// The program is killed with SIGKILL before every single change it makes at the target, and at random moments.
@Suite struct CrashTests {
    static let env = ["PROBE_PACK": "300000"]
    /// A copy that takes no room.
    static func clone(_ a: String, _ b: String) { #expect(copyfile(a, b, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE)) == 0) }
    /// As after a power cut: what was not flushed may hold anything.
    static func spoilUnfinished(_ root: String, _ d: inout Dice) {
        for f in (FileManager.default.enumerator(atPath: root)?.allObjects as? [String]) ?? [] where f.hasSuffix(".part") {
            let u = URL(fileURLWithPath: root + "/" + f), n = (try? Data(contentsOf: u).count) ?? 0
            try? d.data(n == 0 ? 0 : Int.random(in: 0...n, using: &d)).write(to: u)
        }
    }

    @Test func aBackupCanBeKilledAtEveryStep() async throws {
        try await apart {
            let b = try Box(), a = b.path("Tree")
            grow(a, 21, files: 30, big: false)
            let first = describe(a), r = try b.make()
            r.packSize = 300_000
            try b.save(r, [a])
            grow(b.path("Tree/more"), 22, files: 45, big: false)
            let second = describe(a), base = r.place.path
            func kill(_ repo: String, at n: Int) -> (status: Int32, reason: Process.TerminationReason, text: String) { run(probe, [repo, repo + ".cache", "me", "backup", "\(n)", a], Self.env) }
            Self.clone(base, b.path("whole"))
            let whole = kill(b.path("whole"), at: 0), steps = Int(whole.text.split(separator: "\n").last?.split(separator: " ").last ?? "") ?? 0
            #expect(whole.status == 0 && steps > 40, "\(whole.text)")
            let bad = Bad()
            DispatchQueue.concurrentPerform(iterations: 8) { lane in
                for n in stride(from: lane + 1, through: steps, by: 8) {
                    let done = DispatchSemaphore(value: 0)
                    // Threads of the system have little room for deep folders
                    let t = Thread {
                        defer { done.signal() }
                        do {
                            var d = Dice(UInt64(n))
                            let c = b.path("c\(n)")
                            Self.clone(base, c)
                            let x = kill(c, at: n)
                            guard x.reason == .uncaughtSignal else { return bad.add("\(n) was not killed: \(x.text)") }
                            Self.spoilUnfinished(c, &d)
                            let q = try Repository.open(try Place(c), password: word)
                            try q.refresh()
                            guard q.badStates.isEmpty, (1...2).contains(q.states.count), try Check.everything(q).isGood else { return bad.add("\(n) left something damaged") }
                            for s in q.states {
                                let to = "back \(n) \(s.name.prefix(4))"
                                let back = try b.bring(q, s, to: to)
                                let is2 = describe(b.path(to + "/Tree"))
                                if !back.isWhole || (is2 != first && is2 != second) { bad.add("\(n) has a state that is not what was saved") }
                            }
                            // The next one goes on by itself
                            let next = kill(c, at: 0)
                            guard next.status == 0 else { return bad.add("\(n) does not go on: \(next.text)") }
                            try q.refresh()
                            _ = try b.bring(q, q.states[0], to: "next \(n)")
                            if describe(b.path("next \(n)/Tree")) != second { bad.add("\(n): the next state is not right") }
                            if b.files(q).contains(where: { $0.hasSuffix(".part") }) { bad.add("\(n) leaves unfinished files") }
                            if !(try Check.everything(q)).isGood { bad.add("\(n): damage after going on") }
                        } catch { bad.add("\(n): \(error)") }
                    }
                    t.stackSize = 16 << 20
                    t.start()
                    done.wait()
                }
            }
            #expect(bad.all.isEmpty, "\(bad.all)")
            #expect(describe(a) == second)
        }
    }

    @Test func thinningCanBeKilledAtEveryStep() async throws {
        try await apart {
            let b = try Box(), a = b.path("Tree"), r = try b.make()
            r.packSize = 200_000
            // Five states, of which each shares a part with the last one
            var d = Dice(5)
            for turn in 0..<5 {
                for n in 0..<8 where turn == 0 || n % 5 != turn { b.write("Tree/f\(n)", d.data(60_000 + n), old: false) }
                b.write("Tree/same \(turn)", d.data(30_000), old: false)
                try b.save(r, [a])
            }
            let last = describe(a), base = r.place.path
            func thin(_ repo: String, at n: Int) -> (status: Int32, reason: Process.TerminationReason, text: String) { run(probe, [repo, repo + ".cache", "me", "thin", "\(n)", "-"], Self.env) }
            Self.clone(base, b.path("whole"))
            let whole = thin(b.path("whole"), at: 0), steps = Int(whole.text.split(separator: "\n").last?.split(separator: " ").last ?? "") ?? 0
            #expect(whole.status == 0 && whole.text.contains("thin 4 ") && steps > 15, "\(whole.text)")
            for n in 1...max(1, steps) {
                let c = b.path("c\(n)")
                Self.clone(base, c)
                #expect(thin(c, at: n).reason == .uncaughtSignal)
                let q = try Repository.open(try Place(c), password: word)
                try q.refresh()
                #expect(q.badStates.isEmpty && !q.states.isEmpty)
                #expect(try Check.everything(q).isGood, "killed at \(n)")
                #expect(thin(c, at: 0).status == 0)
                try q.refresh()
                #expect(q.states.count == 1)
                #expect(try b.bring(q, q.states[0], to: "back \(n)").isWhole)
                #expect(describe(b.path("back \(n)/Tree")) == last, "killed at \(n)")
            }
        }
    }

    @Test func killedAtRandomMoments() async throws {
        try await apart {
            let b = try Box(), a = b.path("Tree"), r = try b.make(), c = r.place.path
            var d = Dice(UInt64(Date.now.timeIntervalSince1970)), kills = 0
            for n in 0..<12 { b.write("Tree/f\(n)", d.data(3_000_000 + n), old: false) }
            for turn in 0..<14 {
                b.write("Tree/f\(turn % 12)", d.data(4_000_000), old: false)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: probe)
                p.arguments = [c, b.path("cache"), "me", turn % 5 == 4 ? "thin" : "backup", "0", a]
                p.environment = ["PROBE_PACK": "2000000"]
                p.standardOutput = FileHandle.nullDevice
                try p.run()
                usleep(UInt32.random(in: 5_000...250_000, using: &d))
                if p.isRunning { Darwin.kill(p.processIdentifier, SIGKILL); kills += 1 }
                p.waitUntilExit()
                let q = try b.open(r)
                #expect(q.badStates.isEmpty && q.badPacks.isEmpty)
                #expect(try Check.everything(q).isGood)
            }
            #expect(kills > 0)
            try r.refresh()
            let s = try b.save(r, [a]).state
            _ = try b.bring(r, s, to: "x")
            #expect(describe(b.path("x/Tree")) == describe(a))
        }
    }

    /// A state gets its name only when all packs and their folders are flushed.
    @Test func theOrderOfWriting() throws {
        let b = try Box()
        grow(b.path("Tree"), 3, files: 20, big: false)
        let r = try b.make()
        r.packSize = 100_000
        var log: [Place.Step] = []
        r.place.before = { log.append($0) }
        try b.save(r, [b.path("Tree")])
        let state = try #require(log.firstIndex { if case .create(let n) = $0 { n.hasPrefix("states/") } else { false } })
        #expect(!log[state...].contains { if case .create(let n) = $0 { n.hasPrefix("packs/") } else { false } })
        var packs = 0
        for (n, s) in log.enumerated() {
            guard case .rename(let from, let to) = s else { continue }
            #expect(from == to + ".part" && log[n - 1] == .flush(from), "flushed before it gets its name")
            #expect(log[n + 1] == .flushFolder(to.contains("/") ? (to as NSString).deletingLastPathComponent : "."))
            if to.hasPrefix("packs/") { packs += 1; #expect(n < state) }
        }
        #expect(packs > 2)
    }
    final class Bad: @unchecked Sendable { private let turn = NSLock(); private(set) var all: [String] = []; func add(_ s: String) { turn.withLock { all.append(s) } } }
}
