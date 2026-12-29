@testable import BackupCore
import Foundation
import Testing

let word = "a password for tests"
/// Slow derivation is tested once; everywhere else a few rounds do.
let few: UInt32 = 1_000

/// Chance that can be repeated.
struct Dice: RandomNumberGenerator {
    var x: UInt64
    init(_ seed: UInt64) { x = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x &* 0x2545_F491_4F6C_DD1D }
    mutating func data(_ n: Int) -> Data { var d = Data(capacity: n + 8); while d.count < n { withUnsafeBytes(of: next()) { d.append(contentsOf: $0) } }; return Data(d.prefix(n)) }
}

/// A folder of its own for each test, deleted at the end. Nothing outside is touched.
final class Box {
    let root: String
    init() throws {
        root = realPath(NSTemporaryDirectory())! + "/novrin-backup-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/disk", withIntermediateDirectories: true)
        Setup.prepare()
    }
    deinit { Self.free(root); try? FileManager.default.removeItem(atPath: root) }
    /// Takes away flags and permissions that forbid deleting. Links are not followed.
    static func free(_ p: String) {
        var s = stat()
        guard lstat(p, &s) == 0 else { return }
        if s.st_flags != 0 { lchflags(p, 0) }
        let fd = Darwin.open(p, O_SYMLINK | O_NONBLOCK)
        if fd >= 0 { if let a = acl_init(0) { acl_set_fd_np(fd, a, ACL_TYPE_EXTENDED); acl_free(UnsafeMutableRawPointer(a)) }; close(fd) }
        guard s.st_mode & S_IFMT == S_IFDIR else { return }
        chmod(p, 0o700)
        for n in (try? FileManager.default.contentsOfDirectory(atPath: p)) ?? [] { free(p + "/" + n) }
    }
    var disk: String { root + "/disk" }
    func path(_ s: String) -> String { root + "/" + s }
    @discardableResult func folder(_ s: String) -> String { try! FileManager.default.createDirectory(atPath: path(s), withIntermediateDirectories: true); return path(s) }
    func write(_ s: String, _ d: Data, old: Bool = true) {
        folder((s as NSString).deletingLastPathComponent)
        try! d.write(to: URL(fileURLWithPath: path(s)))
        if old { age(path(s)) }
    }
    func write(_ s: String, _ t: String, old: Bool = true) { write(s, Data(t.utf8), old: old) }
    /// Changed an hour ago. The time of the property change is still now, so the app marks it as fresh.
    func age(_ p: String, _ back: Int = 3_600) { var t = [timeval(tv_sec: time(nil) - back, tv_usec: 0), timeval(tv_sec: time(nil) - back, tv_usec: 0)]; lutimes(p, &t) }
    func read(_ s: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: path(s))) }

    func make(_ name: String = "", cache: Bool = false) throws -> Repository { try Repository.create(in: disk, password: word, rounds: few, cache: cache ? URL(fileURLWithPath: path("cache")) : nil) }
    func open(_ r: Repository, cache: Bool = false) throws -> Repository { let x = try Repository.open(try Place(r.place.path), password: word, cache: cache ? URL(fileURLWithPath: path("cache")) : nil); try x.refresh(); return x }
    @discardableResult func save(_ r: Repository, _ folders: [String], leaveOut: [String] = [], thorough: Bool = false) throws -> Backup.Result {
        let l = try Lock(r.place, owner: "me")
        defer { l.release() }
        return try Backup.run(r, folders: folders, leaveOut: leaveOut, thorough: thorough, lock: l)
    }
    /// Brings a whole state back into a new folder.
    func bring(_ r: Repository, _ s: Snapshot, to name: String) throws -> Restore.Result {
        try Restore.run(r, s.folders.map { .init($0.entry, path: $0.path) }, to: folder(name), discard: { _ in Issue.record("nothing is to be replaced") })
    }
    /// All files of the backup.
    func files(_ r: Repository) -> [String] { (FileManager.default.enumerator(atPath: r.place.path)!.allObjects as! [String]).filter { var s = stat(); return lstat(r.place.path + "/" + $0, &s) == 0 && s.st_mode & S_IFMT == S_IFREG }.sorted() }
}

/// Everything about a tree that must come back, read with other means than the app's own.
func describe(_ root: String, times: Bool = true, access: Bool = true) -> [String] {
    var out: [String] = []
    func walk(_ p: String, _ name: String) {
        var s = stat()
        guard lstat(p, &s) == 0 else { out.append("\(name) is gone"); return }
        var line = "\(name) \(String(s.st_mode, radix: 8)) \(s.st_uid):\(s.st_gid) \(s.st_flags & UInt32(UF_SETTABLE) & ~UInt32(0xE0))"
        if times { line += " \(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec) \(s.st_birthtimespec.tv_sec).\(s.st_birthtimespec.tv_nsec)" }
        var list = [CChar](repeating: 0, count: 65_536)
        let n = listxattr(p, &list, list.count, XATTR_NOFOLLOW)
        for a in n > 0 ? list.prefix(n).split(separator: 0).map({ String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }).sorted() : [] where a != "com.apple.provenance" {
            var v = Data(count: max(0, getxattr(p, a, nil, 0, 0, XATTR_NOFOLLOW)))
            _ = v.withUnsafeMutableBytes { getxattr(p, a, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
            line += " [\(a) \(v.count) \(v.hashValue)]"
        }
        if access, let a = acl_get_link_np(p, ACL_TYPE_EXTENDED) { line += " " + String(cString: acl_to_text(a, nil)); acl_free(UnsafeMutableRawPointer(a)) }
        switch s.st_mode & S_IFMT {
        case S_IFREG:
            let d = FileManager.default.contents(atPath: p)
            line += " \(s.st_size) \(d.map { "\($0.hashValue)" } ?? "unread")"
        case S_IFLNK: line += " -> " + ((try? FileManager.default.destinationOfSymbolicLink(atPath: p)) ?? "?")
        default: break
        }
        out.append(line)
        if s.st_mode & S_IFMT == S_IFDIR {
            let fd = Darwin.open(p, O_RDONLY | O_DIRECTORY)
            for n in ((try? names(in: fd)) ?? ["not listed"]).sorted() { walk(p + "/" + n, name + "/" + n) }
        }
    }
    walk(root, "")
    return out
}

/// An invented tree with everything that is odd about files.
func grow(_ root: String, _ seed: UInt64, files: Int = 60, big: Bool = true) {
    var d = Dice(seed)
    let fm = FileManager.default
    try! fm.createDirectory(atPath: root, withIntermediateDirectories: true)
    let odd = ["normal.txt", "with space", " leading", "trailing ", "tab\tname", "new\nline", "ü-composed", "u\u{308}-decomposed-x", "日本語", "🗂 emoji", "back\\slash", "colon:name", "quote\"'", "*?[]", ".hidden", "-rf", "$HOME", "%s%n", String(repeating: "n", count: 255), String(repeating: "é", count: 120), "a.b.c.d", "CON", "~", "#1"]
    var folders = [root]
    for n in 0..<max(4, files / 6) { let p = folders.randomElement(using: &d)! + "/folder \(n) " + odd[Int.random(in: 0..<18, using: &d)]; if (try? fm.createDirectory(atPath: p, withIntermediateDirectories: false)) != nil { folders.append(p) } }
    let sizes = [0, 1, 2, 4_095, 4_096, 100_000, 1 << 20 - 1, 1 << 20, 1 << 20 + 1, 3 << 20 + 17]
    var made: [String] = []
    for n in 0..<files {
        let p = folders.randomElement(using: &d)! + "/" + (n < odd.count ? odd[n] : "file \(n)")
        guard !fm.fileExists(atPath: p) else { continue }
        let size = n % 7 == 0 && big ? sizes[Int.random(in: 0..<sizes.count, using: &d)] : Int.random(in: 0..<20_000, using: &d)
        try! (n % 9 == 0 ? Data(count: size) : d.data(size)).write(to: URL(fileURLWithPath: p))
        made.append(p)
        if n % 4 == 0 { let v = d.data(Int.random(in: 0..<200, using: &d)); v.withUnsafeBytes { _ = setxattr(p, "org.novrin.test.ü \(n)", $0.baseAddress, $0.count, 0, 0) } }
        if n % 13 == 0 { let v = d.data(1_300_000); v.withUnsafeBytes { _ = setxattr(p, "com.apple.ResourceFork", $0.baseAddress, $0.count, 0, 0) } }
    }
    for (n, t) in ["normal.txt", "../outside", "/nowhere/at/all", ".", "🗂 emoji"].enumerated() { try? fm.createSymbolicLink(atPath: folders.randomElement(using: &d)! + "/link \(n)", withDestinationPath: t) }
    // Properties last, since they can forbid writing
    let modes: [mode_t] = [0o644, 0o600, 0o755, 0o400, 0o444, 0o777, 0o4755, 0o2755, 0o1644]
    for (n, p) in made.enumerated() {
        chmod(p, modes.randomElement(using: &d)!)
        var t = [timeval(tv_sec: Int.random(in: 0..<1_700_000_000, using: &d), tv_usec: 0), timeval(tv_sec: Int.random(in: 0..<1_700_000_000, using: &d), tv_usec: Int32.random(in: 0..<999_999, using: &d))]
        utimes(p, &t)
        if n % 11 == 0, let a = acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n") { acl_set_file(p, ACL_TYPE_EXTENDED, a); acl_free(UnsafeMutableRawPointer(a)) }
        if n % 10 == 0 { chflags(p, UInt32(n % 20 == 0 ? UF_HIDDEN : UF_IMMUTABLE)) }
    }
    for f in folders.dropFirst().reversed() {
        "of a folder".utf8CString.withUnsafeBytes { _ = setxattr(f, "org.novrin.folder", $0.baseAddress, 5, 0, 0) }
        chmod(f, [0o755, 0o700, 0o555, 0o1777].randomElement(using: &d)!)
        var t = [timeval(tv_sec: 1_600_000_000, tv_usec: 0), timeval(tv_sec: Int.random(in: 0..<1_700_000_000, using: &d), tv_usec: 7)]
        utimes(f, &t)
    }
}

func run(_ tool: String, _ a: [String], _ env: [String: String] = [:]) -> (status: Int32, reason: Process.TerminationReason, text: String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = a
    p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
    p.standardOutput = pipe
    p.standardError = pipe
    try! p.run()
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, p.terminationReason, String(decoding: d, as: UTF8.self))
}
final class Here {}
/// The program that is killed; it lies beside the tests.
let probe = Bundle(for: Here.self).bundleURL.deletingLastPathComponent().appendingPathComponent("BackupProbe").path
