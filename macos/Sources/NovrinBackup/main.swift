import AppKit
import BackupCore
import NovrinKit
import NovrinUI
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let call = Notification.Name("org.novrin.backup.show")
    let model: BackupModel
    private let folder: AppFolder
    private var claim: Int32 = -1, isEnding = false
    private var appearance: NSKeyValueObservation?
    private(set) lazy var window: NSWindow = {
        let w = AppWindow.make(title: "Novrin Backup", content: RootView(model: model))
        w.isRestorable = false
        w.isReleasedWhenClosed = false
        w.delegate = self
        return w
    }()

    override init() {
        // Whatever is written is for this user alone
        umask(0o077)
        Setup.prepare()
        var folder = AppFolder(app: "Novrin Backup"), outside = Outside.real
        #if DEBUG
        // A debug build without a folder of its own never opens the real list, and never the Keychain, the login items or the Trash
        if let own = Demo.folder { folder = own } else if let d = ProcessInfo.processInfo.environment["NOVRIN_DATA"], !d.isEmpty { folder = AppFolder(url: URL(fileURLWithPath: d, isDirectory: true)) } else { print("A debug build needs NOVRIN_DATA, NOVRIN_DEMO, NOVRIN_SNAPSHOT or NOVRIN_SELFTEST."); exit(2) }
        let real = Outside.real
        outside = .invented(trash: folder.url.appendingPathComponent("Trash"))
        if ProcessInfo.processInfo.environment["NOVRIN_DATA"] != nil { (outside.pickFolders, outside.pickFile, outside.show) = (real.pickFolders, real.pickFile, real.show) }
        #endif
        self.folder = folder
        model = BackupModel(folder: folder, outside: outside)
        super.init()
        do {
            try folder.create()
            claim = open(folder.file("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            if claim < 0 { throw CocoaError(.fileWriteUnknown) }
        } catch { model.problem = "The folder of the app cannot be used: \(error.localizedDescription)"; return }
        if flock(claim, LOCK_EX | LOCK_NB) != 0 {
            DistributedNotificationCenter.default().postNotificationName(Self.call, object: folder.url.path, userInfo: nil, deliverImmediately: true)
            exit(0)
        }
        #if DEBUG
        if Demo.folder != nil { model.rounds = 10_000 }
        #endif
        model.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = menu()
        #if DEBUG
        if let look = ProcessInfo.processInfo.environment["NOVRIN_LOOK"] { NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) }
        #endif
        appearance = NSApp.observe(\.effectiveAppearance, options: [.initial, .new]) { [model] app, _ in
            MainActor.assumeIsolated { model.isLight = app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }
        }
        #if DEBUG
        if Picture.runIfAsked(self) || SelfTest.runIfAsked(self) { return }
        #endif
        DistributedNotificationCenter.default().addObserver(forName: Self.call, object: folder.url.path, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.show() } }
        // Started by macOS at login: without the window
        let e = NSAppleEventManager.shared().currentAppleEvent
        let isLogin = e?.eventID == kAEOpenApplication && e?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !isLogin || model.plans.contains(where: { !model.isOpen($0) && !$0.remembers }) { show() }
        #if DEBUG
        Demo.fill(model)
        #endif
        model.begin()
    }
    func show() { window.makeKeyAndOrderFront(nil); NSApp.activate() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { if !hasVisibleWindows { show() }; return true }
    /// Backups go on when the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isEnding { return .terminateLater }
        isEnding = true
        Task { await model.finish(); NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    #if DEBUG
    func applicationWillTerminate(_ notification: Notification) { Demo.cleanUp() }
    #endif

    private func menu() -> NSMenu {
        func holder(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let h = NSMenuItem(), m = NSMenu(title: title)
            items.forEach(m.addItem)
            h.submenu = m
            return h
        }
        let m = model
        func free(_ go: @escaping @MainActor () -> Void) -> @MainActor () -> Void { { [weak self] in if let w = self?.window, w.attachedSheet == nil { self?.show(); go() } } }
        let file = holder("File", [
            ActionItem("Set Up a Backup…", key: "n", run: free { m.sheet = .make }),
            ActionItem("Open an Existing Backup…", key: "o", run: free { m.sheet = .open }), .separator(),
            ActionItem("Back Up Now", key: "b", run: free { if let p = m.plan { m.section = .backup; m.run(.backup, p.id) } }),
            ActionItem("Test a Sample", key: "t", run: free { if let p = m.plan { m.section = .tests; m.run(.sample, p.id) } }), .separator(),
        ])
        let view = holder("View", Section.allCases.enumerated().map { n, s in ActionItem(s.title, key: s == .settings ? "," : "\(n + 1)", run: free { m.section = s }) } + [.separator(), ActionItem("Show Window", key: "0") { [weak self] in self?.show() }])
        return MainMenu.make(app: "Novrin Backup", extra: [file, view])
    }
}

IconExport.runIfAsked(emblem: .app, palette: .blue)
let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApp.setActivationPolicy(.regular)
NSApp.run()
