import Foundation

/// The files of the user. Everything here only reads.
enum Original {
    struct Failed: Error {
        var code: Int32
        var reason: Omission.Reason { code == EACCES || code == EPERM ? .notAllowed : code == EDEADLK ? .inCloud : .unreadable }
        var words: String { String(cString: strerror(code)) }
    }
    static let dataless: UInt32 = 0x4000_0000
    static let keptFlags = UInt32(UF_NODUMP | UF_IMMUTABLE | UF_APPEND | UF_OPAQUE | UF_HIDDEN)
    /// These belong to macOS; a program cannot put them back.
    static let ownAttributes: Set<Data> = [Data("com.apple.provenance".utf8), Data("com.apple.macl".utf8)]
    /// Folders macOS keeps on every disk.
    static let systemFolders: Set<Data> = Set([".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", ".TemporaryItems"].map { Data($0.utf8) })

    /// For the whole app: reading does not fetch files from iCloud, and does not change the time of last opening.
    static func prepare() {
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        _ = setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_PROCESS, IOPOL_ATIME_UPDATES_OFF)
        var r = rlimit()
        // One open folder for each level, and macOS starts apps with only 256
        if getrlimit(RLIMIT_NOFILE, &r) == 0, r.rlim_cur < 8_192 { r.rlim_cur = min(8_192, r.rlim_max); _ = setrlimit(RLIMIT_NOFILE, &r) }
    }

    static func look(_ folder: Int32, _ name: Data) throws -> stat {
        var s = stat()
        guard name.c({ fstatat(folder, $0, &s, AT_SYMLINK_NOFOLLOW) }) == 0 else { throw Failed(code: errno) }
        return s
    }
    static func open(_ folder: Int32, _ name: Data, _ flags: Int32) throws -> Int32 {
        let fd = name.c { openat(folder, $0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | flags) }
        guard fd >= 0 else { throw Failed(code: errno) }
        return fd
    }
    static func entry(_ kind: Entry.Kind, _ name: Data, _ s: stat) -> Entry {
        var e = Entry(kind: kind, name: name)
        e.mode = UInt32(s.st_mode) & 0o7777
        (e.owner, e.group, e.flags) = (s.st_uid, s.st_gid, s.st_flags & keptFlags)
        (e.changed, e.made) = (Time(s.st_mtimespec), Time(s.st_birthtimespec))
        if kind != .folder { (e.touched, e.number) = (Time(s.st_ctimespec), s.st_ino) }
        if kind == .file { e.size = UInt64(max(0, s.st_size)) }
        return e
    }
    static func isSame(_ a: stat, _ b: stat) -> Bool { a.st_size == b.st_size && Time(a.st_mtimespec) == Time(b.st_mtimespec) && Time(a.st_ctimespec) == Time(b.st_ctimespec) }
    static func isSame(_ e: Entry, _ s: stat) -> Bool { e.kind == .file && e.size == UInt64(max(0, s.st_size)) && e.changed == Time(s.st_mtimespec) && e.touched == Time(s.st_ctimespec) && e.number == s.st_ino }

    static func attributes(_ fd: Int32) throws -> [(Data, Data)] {
        for _ in 0..<5 {
            let n = flistxattr(fd, nil, 0, 0)
            if n < 0 { if errno == ENOTSUP || errno == EPERM { return [] }; throw Failed(code: errno) }
            if n == 0 { return [] }
            var list = [CChar](repeating: 0, count: n)
            let m = flistxattr(fd, &list, n, 0)
            if m < 0 { if errno == ERANGE { continue }; throw Failed(code: errno) }
            var out: [(Data, Data)] = []
            for name in list.prefix(m).split(separator: 0).map({ Data($0.map(UInt8.init(bitPattern:))) }) where !ownAttributes.contains(name) {
                if let v = try value(fd, name) { out.append((name, v)) }
            }
            return out.sorted { $0.0.lexicographicallyPrecedes($1.0) }
        }
        throw Failed(code: EBUSY)
    }
    private static func value(_ fd: Int32, _ name: Data) throws -> Data? {
        for _ in 0..<5 {
            let n = name.c { fgetxattr(fd, $0, nil, 0, 0, 0) }
            if n < 0 { if errno == ENOATTR { return nil }; throw Failed(code: errno) }
            if n == 0 { return Data() }
            var d = Data(count: n)
            let m = d.withUnsafeMutableBytes { p in name.c { fgetxattr(fd, $0, p.baseAddress, n, 0, 0) } }
            if m == n { return d }
            if m < 0, errno == ENOATTR { return nil }
            if m < 0, errno != ERANGE { throw Failed(code: errno) }
        }
        throw Failed(code: EBUSY)
    }
    /// The access list in macOS's text form; empty when there is none.
    static func access(_ fd: Int32) throws -> Data {
        errno = 0
        guard let a = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { if [ENOENT, ENOTSUP, EOPNOTSUPP, EINVAL, 0].contains(errno) { return Data() }; throw Failed(code: errno) }
        defer { acl_free(UnsafeMutableRawPointer(a)) }
        var n = 0
        guard let t = acl_to_text(a, &n) else { throw Failed(code: errno) }
        defer { acl_free(t) }
        return Data(bytes: t, count: n)
    }
    static func target(_ folder: Int32, _ name: Data) throws -> Data {
        var b = [UInt8](repeating: 0, count: 4_096)
        let n = b.withUnsafeMutableBytes { p in name.c { readlinkat(folder, $0, p.baseAddress!.assumingMemoryBound(to: CChar.self), 4_096) } }
        guard n >= 0, n < 4_096 else { throw Failed(code: n < 0 ? errno : ENAMETOOLONG) }
        return Data(b.prefix(n))
    }
}

extension Data {
    /// The bytes as a name for the system.
    func c<T>(_ body: (UnsafePointer<CChar>) -> T) -> T { (self + [0]).withUnsafeBytes { body($0.baseAddress!.assumingMemoryBound(to: CChar.self)) } }
}
/// The real path of something that is there, with `/private` where it belongs.
public func realPath(_ p: String) -> String? { guard let r = realpath(p, nil) else { return nil }; defer { free(r) }; return String(cString: r) }

public enum Setup { public static func prepare() { Original.prepare() } }
