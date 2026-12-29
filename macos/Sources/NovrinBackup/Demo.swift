#if DEBUG
import AppKit
import BackupCore
import NovrinKit

/// `NOVRIN_DEMO=1`, a picture or the self-test: invented files in a folder of their own. Nothing real is read.
@MainActor enum Demo {
    private static let e = ProcessInfo.processInfo.environment
    static let base: URL? = {
        if let own = SelfTest.folder { return own }
        guard e["NOVRIN_DEMO"] != nil || e["NOVRIN_SNAPSHOT"] != nil else { return nil }
        return FileManager.default.temporaryDirectory.appendingPathComponent("novrin-backup-demo-\(getpid())", isDirectory: true)
    }()
    static let folder: AppFolder? = base.map { AppFolder(url: $0.appendingPathComponent("data", isDirectory: true)) }
    static var papers: URL { base!.appendingPathComponent("Papers", isDirectory: true) }
    static var pictures: URL { base!.appendingPathComponent("Pictures", isDirectory: true) }
    static var disk: URL { base!.appendingPathComponent("Harbour Disk", isDirectory: true) }
    static let word = "violet otter climbs lantern"
    /// Only ever the folder made above.
    static func cleanUp() { if SelfTest.folder == nil, let b = base, b.lastPathComponent.hasPrefix("novrin-backup-demo-") { try? FileManager.default.removeItem(at: b) } }
    static func write(_ u: URL, _ s: String) { write(u, Data(s.utf8)) }
    static func write(_ u: URL, _ d: Data) {
        try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! d.write(to: u)
    }
    static func noise(_ n: Int) -> Data { var d = Data(count: n); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, n) }; return d }
    static func makeFiles() {
        try! FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        for (n, t) in ["House/Roof repair quote.txt": "Forty broken tiles, 640.00", "House/Letter to the landlord.txt": "Dear Ms Falk, the radiators have stayed cold.", "Kitchen/Sourdough.txt": "Feed the starter the evening before.", "Travel/Coast in June.txt": "The ferry to the lighthouse leaves at ten.", "Travel/Packing list.txt": "Swimming things, sun cream, binoculars", "Garden/Tomatoes.txt": "Sow them indoors at the end of February.", "Budget 2027.csv": "Item,Amount\nRent,14400\nLathe,8200", "Minutes 3 November.txt": "The neighbours complained about the noise of the saw."] { write(papers.appendingPathComponent(n), t) }
        for n in 1...14 { write(pictures.appendingPathComponent("Harbour/Photo \(String(format: "%02d", n)).jpg"), noise(180_000 + n * 9_000)) }
        write(pictures.appendingPathComponent("Film of the ferry.mov"), noise(9_000_000))
    }
    /// A backup with a few states, in the past as far as the app is told.
    static func fill(_ m: BackupModel) { guard e["NOVRIN_DEMO"] != nil else { return }; makeFiles(); Task { await setUp(m) } }
    static func setUp(_ m: BackupModel) async {
        _ = await m.make(folders: [realPath(papers.path)!, realPath(pictures.path)!], place: disk.path, password: word, remember: false, when: .daily(hour: 20, minute: 0))
        guard let id = m.current else { return }
        for t in ["Forty broken tiles, 700.00", "Forty-two broken tiles, 690.00"] {
            await work(m, .backup, id)
            write(papers.appendingPathComponent("House/Roof repair quote.txt"), t)
        }
        await work(m, .backup, id)
    }
    static func work(_ m: BackupModel, _ k: BackupModel.Job.Kind, _ id: UUID) async { m.run(k, id); while m.jobs[id] != nil { try? await Task.sleep(for: .milliseconds(20)) } }
}

/// `NOVRIN_SNAPSHOT=out.png` writes a picture of the app's own window and quits. `NOVRIN_SCENE` picks what is on it, `NOVRIN_SIZE=1000x640`, `NOVRIN_LOOK=light|dark`.
@MainActor enum Picture {
    static func runIfAsked(_ app: AppDelegate) -> Bool {
        let e = ProcessInfo.processInfo.environment
        guard let path = e["NOVRIN_SNAPSHOT"] else { return false }
        Task {
            let m = app.model, w = app.window, scene = e["NOVRIN_SCENE"] ?? "backup"
            w.setFrameAutosaveName("")
            let size = e["NOVRIN_SIZE"] == "smallest" ? [w.contentMinSize.width, w.contentMinSize.height] : (e["NOVRIN_SIZE"] ?? "1200x740").split(separator: "x").compactMap { Double($0) }
            w.setContentSize(NSSize(width: size[0], height: size[1]))
            w.alphaValue = 0
            w.ignoresMouseEvents = true
            w.orderFrontRegardless()
            Demo.makeFiles()
            func rest(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
            let isEmpty = scene.hasPrefix("first") || scene == "make"
            if !isEmpty { await Demo.setUp(m) }
            let id = m.current, b = m.browser
            switch scene {
            case "make": m.sheet = .make
            case "code": m.sheet = .code(id!)
            case "open": m.sheet = .open
            case "unlock": m.lock(id!); m.sheet = .unlock(id!)
            case "password": m.sheet = .password(id!)
            case "locked": m.lock(id!)
            case "lockedrestore": m.lock(id!); m.section = .restore
            case "running": m.pretend(id!)
            case "trouble", "damage":
                let packs = m.plan!.spot.path + "/packs"
                for f in try! FileManager.default.subpathsOfDirectory(atPath: packs) where f.hasSuffix(".pack") { let p = packs + "/" + f; chmod(p, 0o600); if let h = FileHandle(forUpdatingAtPath: p), let n = try? h.seekToEnd(), n > 3_000_000 { try? h.seek(toOffset: 2_000_000); h.write(Data(repeating: 7, count: 400_000)); try? h.close() } }
                try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: Demo.papers.appendingPathComponent("Budget 2027.csv").path)
                await Demo.work(m, .everything, id!)
                if scene == "damage" { m.section = .tests } else { Demo.write(Demo.papers.appendingPathComponent("Minutes 3 November.txt"), "new"); await Demo.work(m, .backup, id!); m.change(id!) { $0.lastState = .now - 12 * 86_400; $0.lastTrouble = Trouble.gone.errorDescription } }
            case "restore", "search", "ask", "result", "look":
                m.section = .restore
                await rest(0.6)
                if let f = b.rows.first(where: { $0.path.hasSuffix("Papers") }) { b.enter(f.path) }
                await rest(0.4)
                if scene == "search" { b.inAll = true; b.question = "photo 1" } else if let f = b.rows.first(where: { $0.path.hasSuffix(".csv") }) {
                    b.picked = [f.path]
                    let to = Demo.base!.appendingPathComponent("Brought back")
                    Demo.write(to.appendingPathComponent("Budget 2027.csv"), "other")
                    m.outside.pickFolders = { _, _, _ in [to] }
                    if scene == "ask" { b.bringBack(all: false) }
                    if scene == "result" { b.bring(b.pickedItems, to.path, .keepBoth) }
                    if scene == "look" { b.show(f) }
                }
            case "tests": await Demo.work(m, .everything, id!); m.section = .tests
            case "settings": m.section = .settings
            case "firstrestore": m.section = .restore
            case "firsttests": m.section = .tests
            default: break
            }
            await rest(1.4)
            if let y = e["NOVRIN_SCROLL"].flatMap(Double.init) {
                @MainActor func all(_ v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(all) }
                if let s = all(w.contentView!).first(where: { ($0.documentView?.frame.height ?? 0) > $0.frame.height + 40 }) { s.contentView.scroll(to: NSPoint(x: 0, y: y)); s.reflectScrolledClipView(s.contentView) }
                await rest(0.4)
            }
            write(w.attachedSheet ?? w, to: path)
            Demo.cleanUp()
            exit(0)
        }
        return true
    }
    static func write(_ window: NSWindow, to path: String) {
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
extension BackupModel {
    /// For a picture of a backup in the middle.
    func pretend(_ id: UUID) { var j = Job(kind: .backup); (j.progress.files, j.progress.bytes, j.progress.ofBytes, j.progress.added) = (8_412, 21_400_000_000, 54_000_000_000, 1_260_000_000); j.progress.at = plan(id)!.folders[1] + "/Harbour/Photo 07.jpg"; show(j, id) }
}
#endif
