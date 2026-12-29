import BackupCore
import Foundation
import NovrinKit
import Testing
@testable import NovrinBackup

/// The app without its window: invented files in temporary folders, a Keychain and a Trash in memory.
@MainActor @Suite struct ModelTests {
    let base: URL
    init() { Setup.prepare(); base = FileManager.default.temporaryDirectory.appendingPathComponent("novrin-model-\(UUID().uuidString)"); try! FileManager.default.createDirectory(at: base.appendingPathComponent("disk"), withIntermediateDirectories: true); write("a/one.txt", "first"); write("a/sub/two.txt", "second") }
    func write(_ p: String, _ s: String) { let u = base.appendingPathComponent(p); try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try! Data(s.utf8).write(to: u) }
    func path(_ p: String) -> String { realPath(base.appendingPathComponent(p).path)! }
    func model(_ o: Outside? = nil) -> BackupModel { let m = BackupModel(folder: AppFolder(url: base.appendingPathComponent("data")), outside: o ?? .invented(trash: base.appendingPathComponent("trash"))); m.rounds = 1_000; m.start(); return m }
    func done(_ m: BackupModel) async { while m.isWorking { try? await Task.sleep(for: .milliseconds(10)) } }
    func wait(_ c: () -> Bool) async -> Bool { for _ in 0..<1_500 { if c() { return true }; try? await Task.sleep(for: .milliseconds(20)) }; return c() }
    func made(_ m: BackupModel, remember: Bool = false, when: When = .byHand) async throws -> UUID { #expect(await m.make(folders: [path("a")], place: path("disk"), password: "correct horse", remember: remember, when: when) == nil); return try #require(m.current) }
    func end() { try? FileManager.default.removeItem(at: base) }

    @Test func aBackupIsMadeAndFoundAgainAfterAStart() async throws {
        defer { end() }
        let m = model(), id = try await made(m)
        m.run(.backup, id); await done(m)
        let p = try #require(m.plan(id))
        #expect(p.lastState != nil && p.lastFiles == 2 && p.lastTrouble == nil && p.tests.first?.isGood == true)
        // The next start: locked, nothing runs, the password opens it
        let n = model()
        #expect(n.plans.map(\.id) == [id] && !n.isOpen(p) && n.warnings(p).contains { $0.text.hasPrefix("Locked") })
        n.run(.backup, id)
        #expect(n.jobs.isEmpty); if case .unlock = n.sheet {} else { Issue.record("no sheet") }
        #expect(await n.unlock(id, .password("wrong horse"), remember: false) == Trouble.wrongPassword.errorDescription && !n.isOpen(p))
        #expect(await n.unlock(id, .password("correct horse"), remember: false) == nil && n.isOpen(p))
        // Neither password nor key is in the app's folder
        for f in FileManager.default.enumerator(at: base.appendingPathComponent("data"), includingPropertiesForKeys: nil)!.allObjects as! [URL] { #expect((try? Data(contentsOf: f))?.range(of: Data("correct horse".utf8)) == nil) }
    }
    @Test func theKeychainIsUsedOnlyWhenAsked() async throws {
        defer { end() }
        let o = Outside.invented(trash: nil), m = model(o), id = try await made(m), name = m.plan(id)!.repository.hexText
        #expect(o.password(name) == nil)
        #expect(await m.unlock(id, .password("correct horse"), remember: true) == nil)
        #expect(o.password(name) == "correct horse" && m.plan(id)!.remembers)
        let n = model(o)
        #expect(await wait { n.keys[id] != nil })
        #expect(await n.changePassword(id, from: .password("correct horse"), to: "another horse") == nil)
        #expect(o.password(name) == "another horse")
        n.forget(id)
        #expect(o.password(name) == nil && !n.plan(id)!.remembers)
        #expect(await n.unlock(id, .password("another horse"), remember: true) == nil)
        n.takeOut(id)
        #expect(o.password(name) == nil && n.plans.isEmpty)
        #expect(FileManager.default.fileExists(atPath: path("disk/Novrin Backup/keys")))
    }
    @Test func theClockStartsWhatIsDue() async throws {
        defer { end() }
        let m = model(), id = try await made(m, when: .hourly)
        m.sheet = .code(id)
        m.tick(); #expect(await wait { m.there[id] == true }); try await Task.sleep(for: .milliseconds(200))
        #expect(m.jobs.isEmpty && m.plan(id)!.lastState == nil, "not while a sheet is open")
        m.sheet = nil
        m.tick(); #expect(await wait { m.plan(id)!.lastState != nil && !m.isWorking })
        let first = m.plan(id)!.lastState!
        m.tick(first + 3_000); try await Task.sleep(for: .milliseconds(300))
        #expect(m.plan(id)!.states.count == 1)
        m.tick(first + 3_700); #expect(await wait { m.plan(id)!.states.count == 2 && !m.isWorking })
        // The place is away: a warning, no failure; back again: made up for
        try FileManager.default.moveItem(atPath: base.path + "/disk", toPath: base.path + "/away")
        let late = Date.now + 9_000
        m.tick(late); #expect(await wait { m.there[id] == false })
        #expect(m.plan(id)!.lastTrouble == nil && m.warnings(m.plan(id)!).contains { $0.text.contains("not connected") })
        try FileManager.default.moveItem(atPath: base.path + "/away", toPath: base.path + "/disk")
        m.tick(late); #expect(await wait { m.plan(id)!.states.count == 3 && !m.isWorking })
        #expect(m.there[id] == true)
    }
    @Test func aDiskThatIsConnected() async throws {
        defer { end() }
        let m = model(), id = try await made(m, when: .connected)
        defer { m.end() }
        m.begin()
        #expect(await wait { m.plan(id)!.states.count == 1 && !m.isWorking }, "at the start")
        m.change(id) { $0.lastState = .now - 7_200 }
        m.lookAround(); try await Task.sleep(for: .milliseconds(300))
        #expect(m.plan(id)!.states.count == 1, "it was there all the time")
        try FileManager.default.moveItem(atPath: base.path + "/disk", toPath: base.path + "/away")
        m.lookAround(); #expect(await wait { m.there[id] == false })
        // It comes while the app is looking
        m.lookAround()
        try FileManager.default.moveItem(atPath: base.path + "/away", toPath: base.path + "/disk")
        m.lookAround()
        #expect(await wait { m.plan(id)!.states.count == 2 && !m.isWorking }, "it came back")
    }
    /// The clock looked for a test that was due, and so was the first to see the disk.
    @Test func aDiskThatTheClockSeesFirst() async throws {
        defer { end() }
        let m = model(), id = try await made(m, when: .connected)
        m.run(.backup, id); await done(m)
        try FileManager.default.moveItem(atPath: base.path + "/disk", toPath: base.path + "/away")
        m.lookAround(); #expect(await wait { m.there[id] == false })
        m.change(id) { $0.lastState = .now - 7_200 }
        try FileManager.default.moveItem(atPath: base.path + "/away", toPath: base.path + "/disk")
        m.tick(.now + 8 * 86_400)
        #expect(await wait { m.plan(id)!.states.count == 2 && !m.isWorking })
    }
    /// The disk was there first, the password came later; or a sheet was open.
    @Test func aDiskThatWasConnectedWhileLocked() async throws {
        defer { end() }
        let first = model(), id = try await made(first, when: .connected), m = model()
        defer { m.end() }
        m.begin()
        #expect(await wait { m.there[id] == true })
        #expect(m.jobs.isEmpty)
        m.sheet = .unlock(id)
        #expect(await m.unlock(id, .password("correct horse"), remember: false) == nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(m.jobs.isEmpty && m.plan(id)!.states.isEmpty, "the sheet is still open")
        m.sheet = nil
        #expect(await wait { m.plan(id)!.states.count == 1 && !m.isWorking })
        // Once is enough
        m.sheet = .code(id); m.sheet = nil; try await Task.sleep(for: .milliseconds(200))
        #expect(m.plan(id)!.states.count == 1 && m.jobs.isEmpty)
    }
    /// How a backup was thinned is not known when it is opened anew, so nothing is deleted.
    @Test func openingAgainDeletesNothing() async throws {
        defer { end() }
        let m = model(), id = try await made(m)
        m.change(id) { $0.rule.isOn = false }
        for n in 0..<4 { write("a/one.txt", "\(n)"); m.run(.backup, id); await done(m) }
        let all = m.plan(id)!.states.count
        m.takeOut(id)
        #expect(await m.openExisting(path("disk/Novrin Backup"), .password("correct horse"), remember: false) == nil)
        let new = try #require(m.current)
        // Years later by the rule: with it only the newest would stay
        m.change(new) { $0.folders = [path("a")]; ($0.rule.hours, $0.rule.days, $0.rule.weeks, $0.rule.months) = (0, 0, 0, 0) }
        m.run(.backup, new); await done(m)
        #expect(all == 4 && m.plan(new)!.states.count == 5 && !m.plan(new)!.rule.isOn)
    }
    @Test func whatWasNotBroughtBackStaysOnTheScreen() async throws {
        defer { end() }
        let m = model(), id = try await made(m), b = m.browser
        m.run(.backup, id); await done(m)
        m.section = .restore; b.refresh()
        #expect(await wait { b.rows.count == 1 && !b.isLoading })
        b.bring([.init(b.rows[0].entry, path: b.rows[0].path)], path("disk/Novrin Backup") + "/../..", .keepBoth); await done(m)
        #expect(b.result != nil)
        m.section = .backup
        m.run(.backup, id); await done(m)
        m.lock(id)
        #expect(b.result != nil)
    }
    @Test func nothingStartsWhileQuitting() async throws {
        defer { end() }
        let m = model(), id = try await made(m)
        await m.finish()
        m.run(.backup, id)
        #expect(m.jobs.isEmpty)
    }
    @Test func aStoppedBackupStaysStoppedForAWhile() async throws {
        defer { end() }
        for n in 0..<3_000 { write("a/many/\(n % 40)/\(n)", "\(n)") }
        let m = model(), id = try await made(m, when: .hourly)
        m.run(.backup, id); m.stop(id); await done(m)
        let p = m.plan(id)!
        #expect(p.lastState == nil && p.lastTrouble == nil && !p.isDue() && p.isDue(.now + 1_900) && m.messages.isEmpty)
    }
    @Test func quittingStopsWhatRunsAndTheBackupStaysGood() async throws {
        defer { end() }
        for n in 0..<3_000 { write("a/many/\(n % 40)/\(n)", "\(n)") }
        let m = model(), id = try await made(m)
        m.run(.backup, id)
        await m.finish()
        #expect(!m.isWorking)
        let n = model()
        _ = await n.unlock(id, .password("correct horse"), remember: false)
        n.run(.backup, id); await done(n)
        n.run(.everything, id); await done(n)
        #expect(n.plan(id)!.lastFiles == 3_002 && n.plan(id)!.lastFull?.isGood == true)
    }
    @Test func whatTheUserChangesMeanwhileStays() async throws {
        defer { end() }
        for n in 0..<2_000 { write("a/many/\(n % 40)/\(n)", "\(n)") }
        let m = model(), id = try await made(m)
        m.run(.backup, id)
        m.change(id) { $0.oldDays = 30; $0.when = .hourly; $0.rule.days = 7 }
        await done(m)
        let p = model().plan(id)!
        #expect(p.oldDays == 30 && p.when == .hourly && p.rule.days == 7 && p.lastFiles == 2_002)
    }
    @Test func foldersInsideOthersAndTheBackupItself() async throws {
        defer { end() }
        let m = model(), id = try await made(m)
        var all = [path("a/sub")]
        m.add([URL(fileURLWithPath: path("a"))], to: &all, place: nil)
        #expect(all == [path("a")])
        m.add([URL(fileURLWithPath: path("a/sub")), URL(fileURLWithPath: path("a")), URL(fileURLWithPath: path("disk/Novrin Backup/packs"))], to: &all, place: m.plan(id)!.spot.path)
        #expect(all == [path("a")] && m.messages.count == 3)
    }
    @Test func aBackupOfAnotherMacIsOpenedWithTheCode() async throws {
        defer { end() }
        let m = model(), id = try await made(m)
        m.run(.backup, id); await done(m)
        let older = try await m.makeCode(id).get(), code = try await m.makeCode(id).get()
        await m.confirmCode(id, code)
        #expect(m.messages.isEmpty)
        #expect(await m.unlock(id, .code(older), remember: false) == Trouble.wrongCode.errorDescription)
        m.takeOut(id)
        #expect(await m.openExisting(path("disk/Novrin Backup"), .code("ABCD"), remember: false) != nil)
        #expect(await m.openExisting(path("disk"), .code(code), remember: false) == Trouble.notABackup.errorDescription)
        #expect(await m.openExisting(path("disk/Novrin Backup"), .code(code.lowercased()), remember: false) == nil)
        let p = try #require(m.plan)
        #expect(p.folders.isEmpty && p.lastFiles == 2 && !p.isDue() && m.isOpen(p))
        #expect(await m.openExisting(path("disk/Novrin Backup"), .code(code), remember: false)?.contains("already") == true)
        #expect(m.plans.count == 1)
    }
    @Test func lookingAndBringingBack() async throws {
        defer { end() }
        let m = model(), id = try await made(m), b = m.browser
        m.run(.backup, id); await done(m)
        m.section = .restore; b.refresh()
        #expect(await wait { b.rows.count == 1 && !b.isLoading })
        b.enter(b.rows[0].path); #expect(await wait { b.rows.map(\.entry.title) == ["sub", "one.txt"] && !b.isLoading })
        b.picked = [b.rows[1].path]
        // Another backup meanwhile: what was picked stays picked
        write("a/one.txt", "changed"); m.run(.backup, id); await done(m)
        #expect(await wait { b.states.count == 2 && !b.isLoading })
        #expect(b.picked.count == 1 && b.pickedItems.count == 1)
        let to = base.appendingPathComponent("back"); write("back/one.txt", "mine")
        m.outside.pickFolders = { _, _, _ in [to] }
        b.bringBack(all: false)
        let ask = try #require(b.ask)
        #expect(ask.taken.map(\.name) == ["one.txt"] && !b.isRestoring)
        b.bring(ask.items, ask.target, .keepBoth); await done(m)
        #expect(try String(contentsOf: to.appendingPathComponent("one.txt"), encoding: .utf8) == "mine")
        #expect(b.result?.files == 1 && b.result?.renamed.count == 1)
        b.bring(ask.items, ask.target, .replace); await done(m)
        #expect(try String(contentsOf: to.appendingPathComponent("one.txt"), encoding: .utf8) == "first")
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path + "/trash").count == 1)
        // Another date, and at once into its folder: never the content of the date before
        let old = b.states.last!.name, new = b.states.first!.name
        for (name, size) in [(new, 7), (old, 5), (new, 7)] {
            let row = path("a")
            b.state = name; b.enter(row)
            #expect(b.rows.isEmpty)
            #expect(await wait { b.rows.count == 2 && !b.isLoading })
            #expect(b.rows.last?.entry.size == UInt64(size))
        }
        b.state = old; b.enter(path("a")); #expect(await wait { b.rows.count == 2 && !b.isLoading })
        // A look is a copy that goes away
        b.show(b.rows[1]); #expect(await wait { b.look != nil })
        let u = try #require(b.look?.url)
        #expect(try String(contentsOf: u, encoding: .utf8) == "first")
        #expect(u.path.hasSuffix("one.txt") && u.path.contains("/data/Look/"))
        b.endLook()
        #expect(!FileManager.default.fileExists(atPath: u.path))
        b.question = "TWO"; #expect(await wait { b.hits?.count == 1 })
        b.question = "one"; #expect(await wait { b.hits?.first?.entry.size == 5 })
        b.state = new
        #expect(b.hits?.isEmpty == true)
        #expect(await wait { b.hits?.first?.entry.size == 7 && !b.isLoading })
        b.question = ""
        #expect(b.hits == nil)
    }
    @Test func aDamagedListOfBackupsIsNotSilent() async throws {
        defer { end() }
        write("data/plans.json", "{ broken")
        let m = model()
        #expect(m.plans.isEmpty && m.messages.first?.contains("damaged") == true)
    }
    @Test func aTestThatFailsIsSaid() async throws {
        defer { end() }
        let m = model(), id = try await made(m)
        m.run(.backup, id); await done(m)
        let later = Date.now + 8 * 86_400
        #expect(m.plan(id)!.isTestDue(later))
        try FileManager.default.moveItem(atPath: base.path + "/disk", toPath: base.path + "/away")
        m.run(.sample, id); await done(m)
        let p = m.plan(id)!
        #expect(p.testTrouble != nil && m.warnings(p).contains { $0.text.contains("test could not be made") } && !p.isTestDue(.now + 3_600))
    }
    @Test func thePageOfTheRecoverySheet() throws {
        let t = RecoverySheet.text("ABCD-EFGH-JKMN-PQRS-TVWX-YZ01-2345-6789-ABCD", name: "Disk", place: "/Volumes/Disk/Novrin Backup", made: .now)
        #expect(t.string.contains("ABCD  EFGH  JKMN\nPQRS  TVWX  YZ01\n2345  6789  ABCD") && t.string.contains("/Volumes/Disk"))
        #expect(RecoverySheet.pdf(t).starts(with: Data("%PDF".utf8)))
    }
}
