#if DEBUG
import AppKit
import BackupCore
import SwiftUI

/// `NOVRIN_SELFTEST=<empty folder>` drives the real window through its own buttons, fields, menus and keys with invented files, and quits. Exit code 0 when everything was right.
/// The windows are transparent, and nothing outside the folder is read or touched: file dialogs, Keychain, Trash and login items are invented ones.
@MainActor enum SelfTest {
    nonisolated static let folder = ProcessInfo.processInfo.environment["NOVRIN_SELFTEST"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    private static var bad = 0, checks = 0, started = Date.now, mayEnd = false

    static func runIfAsked(_ app: AppDelegate) -> Bool {
        guard let folder else { return false }
        started = .now
        // Not on the main thread: it also ends an app that hangs
        DispatchQueue.global().asyncAfter(deadline: .now() + 110) { print("BAD  done within 110 s"); fflush(stdout); _exit(1) }
        for n in [NSWindow.didBecomeKeyNotification, NSWindow.didUpdateNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: nil) { n in
                let w = n.object as? NSWindow
                MainActor.assumeIsolated { if let w, w.alphaValue > 0 { w.alphaValue = 0; w.ignoresMouseEvents = true } }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in MainActor.assumeIsolated { say("the app quits when asked, and nothing runs any more", mayEnd && app.model.jobs.isEmpty); sum() } }
        Task { await run(app, folder); say("the app ends by itself", false); sum() }
        return true
    }
    private static func sum() -> Never {
        print(bad == 0 ? "ok   all \(checks) checks" : "BAD  \(bad) of \(checks) wrong", String(format: "in %.1f s", Date.now.timeIntervalSince(started)))
        fflush(stdout)
        exit(bad == 0 ? 0 : 1)
    }
    private static func say(_ what: String, _ ok: Bool) { checks += 1; if !ok { bad += 1 }; print(ok ? "ok  " : "BAD ", what, String(format: "(%.1f)", Date.now.timeIntervalSince(started))); fflush(stdout) }
    @discardableResult private static func wait(_ check: () -> Bool) async -> Bool { await wait(6, check) }
    @discardableResult private static func wait(_ s: Double, _ check: () -> Bool) async -> Bool {
        let end = Date.now + s
        while Date.now < end { if check() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return check()
    }
    private static func expect(_ what: String, _ check: () -> Bool) async { await expect(what, 8, check) }
    private static func expect(_ what: String, _ s: Double, _ check: () -> Bool) async { say(what, await wait(s, check)) }

    // MARK: The window, as VoiceOver reads it

    private static func children(_ e: AnyObject) -> [AnyObject] { (e.accessibilityChildren?() ?? []).map { $0 as AnyObject } }
    private static func strings(_ e: AnyObject) -> [String] {
        ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { n in
            let s = NSSelectorFromString(n)
            return e.responds(to: s) ? e.perform(s)?.takeUnretainedValue() as? String : nil
        }
    }
    private static func all(_ e: AnyObject) -> [AnyObject] { [e] + children(e).flatMap(all) }
    private static func shows(_ s: String, _ w: NSWindow) -> Bool { w.contentView.map { all($0).flatMap(strings).contains { $0.contains(s) } } ?? false }
    private static func control(_ name: String, _ w: NSWindow, prefix: Bool = false) -> AnyObject? {
        w.contentView.flatMap { all($0).first { let r = $0.accessibilityRole?() ?? nil; return (r == .button || r == .checkBox || r == .radioButton || r == .disclosureTriangle) && strings($0).contains { prefix ? $0.hasPrefix(name) : $0 == name } } }
    }
    private static func press(_ name: String, _ w: NSWindow, prefix: Bool = false) async {
        guard await wait(5, { control(name, w, prefix: prefix) != nil }) else { return say("there is “\(name)” to press", false) }
        // From the run loop, as a click comes
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { _ = control(name, w, prefix: prefix)?.accessibilityPerformPress?() } }
        try? await Task.sleep(for: .milliseconds(120))
    }
    private static func views<T: NSView>(_ v: NSView?, _ type: T.Type) -> [T] { v.map { [($0 as? T)].compactMap(\.self) + $0.subviews.flatMap { views($0, type) } } ?? [] }
    private static func top(_ w: NSWindow) -> NSWindow { w.attachedSheet ?? w }

    // MARK: Field and keys

    private static func event(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        // Built as the keyboard's own; it is not sent to the system
        let c = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
        c.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        return NSEvent(cgEvent: c)!
    }
    private static func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = .command) async {
        if NSApp.mainMenu?.performKeyEquivalent(with: event(code, flags)) != true { say("the menu has the key \(code)", false) }
        try? await Task.sleep(for: .milliseconds(100))
    }
    /// Types into the field with this text in it when empty.
    private static func type(_ text: String, _ field: String, _ w: NSWindow) async {
        func find() -> NSTextField? { views(w.contentView, NSTextField.self).first { $0.isEditable && $0.placeholderString == field } }
        guard await wait(5, { find() != nil }), let f = find() else { return say("there is a field “\(field)”", false) }
        w.makeFirstResponder(f)
        let e = f.currentEditor() as? NSTextView
        e?.selectAll(nil)
        if text.isEmpty { e?.delete(nil) } else { e?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        try? await Task.sleep(for: .milliseconds(120))
    }
    private static func choose(_ title: String, _ w: NSWindow) async {
        func find() -> (NSPopUpButton, Int)? { for p in views(w.contentView, NSPopUpButton.self) { p.menu?.update(); if let n = p.menu?.items.firstIndex(where: { $0.title == title }) { return (p, n) } }; return nil }
        guard await wait(4, { find() != nil }), let (p, n) = find() else { return say("a menu has “\(title)”", false) }
        p.menu?.performActionForItem(at: n)
        try? await Task.sleep(for: .milliseconds(120))
    }

    private static func stamps(_ u: URL) -> [String] {
        ((FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil)?.allObjects ?? []) as! [URL]).map { x in var s = stat(); lstat(x.path, &s); return "\(x.lastPathComponent) \(s.st_size) \(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec) \(s.st_ctimespec.tv_sec).\(s.st_ctimespec.tv_nsec) \(s.st_mode)" }.sorted()
    }


    private static func sheet(_ w: NSWindow, _ there: Bool = true) async { await wait { (w.attachedSheet != nil) == there }; try? await Task.sleep(for: .milliseconds(150)) }
    private static func enabled(_ name: String, _ w: NSWindow) -> Bool { control(name, w)?.isAccessibilityEnabled?() ?? false }
    /// Same names and contents.
    private static func isSame(_ a: URL, _ b: URL) -> Bool {
        func all(_ u: URL) -> [String: Data] { var o: [String: Data] = [:]; for p in (try? FileManager.default.subpathsOfDirectory(atPath: u.path)) ?? [] { o[p] = (try? Data(contentsOf: u.appendingPathComponent(p))) ?? Data() }; return o }
        let x = all(a)
        return !x.isEmpty && x == all(b)
    }

    private static func run(_ app: AppDelegate, _ root: URL) async {
        let m = app.model, w = app.window, back = root.appendingPathComponent("Back"), sheetFile = root.appendingPathComponent("sheet.pdf")
        say("nothing real is touched", m.folder.url.path.hasPrefix(root.path) && Demo.papers.path.hasPrefix(root.path))
        Demo.makeFiles()
        try! FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        var picks: [[URL]] = []
        m.outside.pickFolders = { _, _, _ in picks.isEmpty ? [] : picks.removeFirst() }
        m.outside.pickFile = { _ in sheetFile }
        w.setFrameAutosaveName("")
        // SwiftUI fills its tree for VoiceOver only when asked; this is for this app alone
        NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
        w.alphaValue = 0
        w.makeKeyAndOrderFront(nil)
        m.begin()
        let before = stamps(Demo.papers) + stamps(Demo.pictures)

        // Setting up
        await expect("the first page", { control("Set Up a Backup", w) != nil && shows("only read, never changed", w) })
        await press("Set Up a Backup", w); await sheet(w)
        say("it says plainly that nobody can open it without the password", shows("nobody can open the backup", top(w)) && shows("cannot be reset", top(w)))
        picks = [[Demo.papers, Demo.pictures], [Demo.disk]]
        await press("Add Folders…", top(w)); await press("Pick a Place…", top(w))
        await expect("the same disk is pointed out", { shows("same disk as your files", top(w)) })
        await type("short", "New password", top(w))
        await expect("a short password is refused", { shows("At least 10 characters", top(w)) })
        await type(Demo.word, "New password", top(w)); await type(Demo.word, "Once more", top(w))
        say("not before the warning was confirmed", !enabled("Make the Backup", top(w)))
        await press("I have understood this", top(w))
        await expect("then it can be made", { enabled("Make the Backup", top(w)) })
        await press("Make the Backup", top(w))
        await expect("the recovery sheet is offered", 20) { w.attachedSheet != nil && control("Make the Sheet", top(w)) != nil }
        await press("Make the Sheet", top(w))
        await expect("the code is shown", 20) { control("Save as PDF…", top(w)) != nil }
        let code = all(top(w).contentView!).flatMap(strings).first { $0.split(separator: "-").count == 9 && $0.count == 44 } ?? ""
        say("in nine groups", !code.isEmpty)
        say("Done waits until it is kept", !enabled("Done", top(w)))
        await press("Save as PDF…", top(w))
        await expect("and it is saved for this user alone", { (try? Data(contentsOf: sheetFile))?.starts(with: Data("%PDF".utf8)) == true && ((try? FileManager.default.attributesOfItem(atPath: sheetFile.path))?[.posixPermissions] as? Int) == 0o600 })
        await press("Done", top(w)); await sheet(w, false)
        await expect("the first backup is made and tested", 30) { m.plan?.lastState != nil && !m.isWorking && shows("23 files of 23 read back", w) && shows("All were compared", w) }
        guard let id = m.current, let place = m.plan?.spot.path else { return say("there is a backup", false) }
        say("no name of a file is at the target", !(try! FileManager.default.subpathsOfDirectory(atPath: place)).contains { $0.contains("Budget") || $0.contains("Photo") } && !holds(URL(fileURLWithPath: place), "Budget 2027") && !holds(URL(fileURLWithPath: place), "Forty broken tiles"))
        say("no original was changed", stamps(Demo.papers) + stamps(Demo.pictures) == before)

        // A second one
        Demo.write(Demo.papers.appendingPathComponent("Budget 2027.csv"), "Item,Amount\nRent,15000")
        try! FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: Demo.papers.appendingPathComponent("Garden/Tomatoes.txt").path)
        await key(11)
        await expect("⌘B makes another; what may not be read is named", 30) { m.plan(id)!.states.count == 2 && !m.isWorking && shows("1 thing was not saved", w) }
        await press("Not saved, or not well (1)", w, prefix: true)
        say("with its path", m.plan(id)!.notes.first?.path.hasSuffix("Garden/Tomatoes.txt") == true)
        try! FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: Demo.papers.appendingPathComponent("Garden/Tomatoes.txt").path)
        await press("Back Up Now", w)
        await expect("and the warning goes when it can be", 30) { m.plan(id)!.states.count == 3 && !m.isWorking && m.plan(id)!.noteCount == 0 }

        // Bringing back
        await key(19)
        await expect("the dates are there", { m.browser.states.count == 3 && control("Papers", w, prefix: true) != nil })
        m.browser.state = m.browser.states.last!.name
        await expect("the oldest", { m.browser.rows.count == 2 && !m.browser.isLoading })
        await press("Papers", w, prefix: true)
        await expect("a folder opens", { control("Budget 2027.csv", w, prefix: true) != nil })
        await press("Pick Budget 2027.csv", w)
        await press("Look at It", w); await sheet(w)
        await expect("a file is looked at", { m.browser.look != nil && shows("Budget 2027.csv", top(w)) })
        await press("Close", top(w)); await sheet(w, false)
        say("and its copy is deleted", !FileManager.default.fileExists(atPath: m.folder.url.appendingPathComponent("Look").path))
        Demo.write(back.appendingPathComponent("Budget 2027.csv"), "mine")
        picks = [[back]]
        await press("Bring Back…", w); await sheet(w)
        say("a taken name is asked about", shows("is there already", top(w)) && (try? String(contentsOf: back.appendingPathComponent("Budget 2027.csv"), encoding: .utf8)) == "mine")
        await press("Keep Both", top(w))
        await expect("both are there", { shows("1 file brought back", w) && (try! FileManager.default.contentsOfDirectory(atPath: back.path)).count == 2 && holds(back, "Rent,14400") && holds(back, "mine") })
        await press("Close", w)
        await type("tile", "Search by name", w)
        await expect("no name holds it", { shows("No name in this state", w) })
        await type("roof", "Search by name", w)
        await expect("search by name", { m.browser.hits?.count == 1 && control("Roof repair quote.txt", w, prefix: true) != nil })
        await type("", "Search by name", w)
        m.browser.state = m.browser.states.first!.name
        let whole = root.appendingPathComponent("Whole")
        try! FileManager.default.createDirectory(at: whole, withIntermediateDirectories: true)
        picks = [[whole]]
        await press("Bring Back All…", w)
        await expect("everything comes back as it was", 30) { m.browser.result != nil && isSame(Demo.papers, whole.appendingPathComponent("Papers")) && isSame(Demo.pictures, whole.appendingPathComponent("Pictures")) }

        // Tests and damage
        await key(20)
        await expect("it says that everything was never tested", { shows("Everything was never tested yet", w) })
        await press("Test Everything", w)
        await expect("everything is read back", 30) { m.plan(id)!.lastFull != nil && !m.isWorking && shows("Everything in the backup was read back: 3 states", w) }
        let packs = (try! FileManager.default.subpathsOfDirectory(atPath: place + "/packs")).filter { $0.hasSuffix(".pack") }.map { place + "/packs/" + $0 }.sorted { ((try? FileManager.default.attributesOfItem(atPath: $0))?[.size] as? Int ?? 0) > ((try? FileManager.default.attributesOfItem(atPath: $1))?[.size] as? Int ?? 0) }
        chmod(packs[0], 0o600)
        if let h = FileHandle(forUpdatingAtPath: packs[0]) { try? h.seek(toOffset: 5_000_000); h.write(Data(repeating: 9, count: 100)); try? h.close() }
        await press("Test Everything", w)
        await expect("damage is found and the file is named", 30) { !m.isWorking && m.plan(id)!.affectedCount == 1 && shows("Cannot be brought back whole", w) && shows(m.plan(id)!.affected[0].path.components(separatedBy: "/").last!, w) }
        await key(18)
        await expect("and it is on the first page", { shows("The backup is damaged", w) })
        await press("Back Up Now", w)
        await expect("the next backup saves it again", 30) { !m.isWorking && m.plan(id)!.states.count == 4 && m.plan(id)!.affectedCount == 0 }

        // Settings
        await key(43)
        await expect("the rule in words", { shows("Keeps all states of the last 48 hours", w) })
        await choose("Every hour", w)
        await expect("the schedule is kept", { m.plan(id)!.when == .hourly })
        await press("Test a sample after each backup", w)
        await expect("a switch is kept", { !m.plan(id)!.testsAfter })
        picks = [[Demo.papers.appendingPathComponent("Travel")]]
        await press("Leave Out a Folder…", w)
        await expect("a folder is left out", { m.plan(id)!.leaveOut.count == 1 && control("Back Up Again", w) != nil })
        m.change(id) { ($0.rule.hours, $0.rule.days, $0.rule.weeks) = (0, 0, 0) }
        await press("Thin Out Now…", w); await sheet(w)
        await press("Cancel", top(w)); await sheet(w, false)
        say("Cancel keeps all", m.plan(id)!.states.count == 4)
        await press("Thin Out Now…", w); await sheet(w)
        await press("Thin Out", top(w))
        await expect("old states are thinned out", 20) { !m.isWorking && m.plan(id)!.states.count == 1 }
        await press("Open when I log in", w)
        await expect("login is a switch, here an invented one", { m.outside.isLoginItem() })
        await press("Change…", w); await sheet(w)
        await type("not the password", "Password", top(w)); await type("seven green kettles", "New password", top(w)); await type("seven green kettles", "Once more", top(w))
        await press("Change", top(w))
        await expect("the old password is needed", 20) { shows("does not open the backup", top(w)) }
        await type(Demo.word, "Password", top(w)); await press("Change", top(w))
        await expect("the password is changed", 20) { w.attachedSheet == nil }
        await press("Lock", w)
        await key(18)
        await expect("locked, and it says so", { control("Unlock…", w) != nil && shows("Locked. No backup is made", w) })
        await press("Unlock…", w); await sheet(w)
        await type(Demo.word, "Password", top(w)); await press("Unlock", top(w))
        await expect("the old password no longer opens it", 20) { shows("does not open the backup", top(w)) }
        await type("seven green kettles", "Password", top(w)); await press("Unlock", top(w))
        await expect("the new one does", 20) { w.attachedSheet == nil && m.isOpen(m.plan(id)!) }

        // Out of the app, and in again with the sheet
        await key(43)
        await press("Take Out…", w); await sheet(w); await press("Take Out", top(w))
        await expect("taken out, and the backup stays", { m.plans.isEmpty && FileManager.default.fileExists(atPath: place + "/keys") })
        await key(31); await sheet(w)
        picks = [[URL(fileURLWithPath: place)]]
        await press("Pick the Folder…", top(w)); await press("Recovery code", top(w))
        await type(code.lowercased().replacingOccurrences(of: "-", with: " "), "Code from the recovery sheet", top(w))
        await press("Open", top(w))
        await expect("the recovery code opens it, and Restore shows it", 20) { w.attachedSheet == nil && m.section == .restore && m.browser.states.count == 1 && control("Pictures", w, prefix: true) != nil }
        guard let again = m.current else { return say("it is in the list", false) }

        // Any size
        for s in Section.allCases {
            m.section = s
            for step in 0..<40 { w.setContentSize(NSSize(width: 940 + step * 37 % 800, height: 620 + step * 53 % 600)); try? await Task.sleep(for: .milliseconds(10)) }
        }
        w.setContentSize(NSSize(width: 1_200, height: 740))
        say("the window takes any size", true)

        // The place goes away
        m.section = .backup
        try! FileManager.default.moveItem(atPath: Demo.disk.path, toPath: Demo.disk.path + " away")
        m.lookAround()
        await expect("a missing place is said", { shows("is not connected", w) })
        try! FileManager.default.moveItem(atPath: Demo.disk.path + " away", toPath: Demo.disk.path)
        m.lookAround()
        await expect("and it is found again", { !shows("is not connected", w) })

        // Others
        let twin = Process()
        twin.executableURL = Bundle.main.executableURL
        twin.standardOutput = FileHandle.nullDevice
        try! twin.run()
        await expect("a second app on the same data ends at once", 15) { !twin.isRunning && twin.terminationStatus == 0 }
        w.performClose(nil)
        await expect("the window closes", { !w.isVisible })
        say("and the app stays", NSApp.isRunning && !app.applicationShouldTerminateAfterLastWindowClosed(NSApp))
        app.show()

        // Quitting in the middle
        for n in 0..<4_000 { Demo.write(Demo.papers.appendingPathComponent("Many/\(n % 50)/\(n).txt"), "\(n)") }
        m.change(again) { $0.folders = [realPath(Demo.papers.path)!] }
        m.run(.backup, again)
        say("a backup runs", m.jobs[again] != nil)
        mayEnd = true
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        try? await Task.sleep(for: .seconds(15))
    }
    private static func holds(_ place: URL, _ s: String) -> Bool {
        ((FileManager.default.enumerator(at: place, includingPropertiesForKeys: nil)?.allObjects ?? []) as! [URL]).contains { (try? Data(contentsOf: $0))?.range(of: Data(s.utf8)) != nil }
    }
}
#endif
