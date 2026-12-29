import Foundation

/// The folder of the backup at the target. Everything goes through the folder that was opened at the start: when the disk is pulled out,
/// writing fails, and can never land in a folder of the same name on another disk.
public final class Place: @unchecked Sendable {
    /// Each change at the target, before it happens. Tests stop, fail or kill here.
    public enum Step: Equatable, Sendable { case makeFolder(String), create(String), write(String, Int), flush(String), rename(String, String), flushFolder(String), remove(String) }

    public let path: String
    let root: Int32
    let device: dev_t, number: ino_t
    public var before: ((Step) throws -> Void)?

    public init(_ path: String) throws {
        self.path = path
        root = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw errno == ENOTDIR || errno == ELOOP ? Trouble.notABackup : Trouble.file("The place cannot be opened", errno) }
        var s = stat()
        guard fstat(root, &s) == 0 else { let e = errno; close(root); throw Trouble.file("The place cannot be opened", e) }
        (device, number) = (s.st_dev, s.st_ino)
    }
    deinit { close(root) }

    /// Whether the disk or server is still there, with the backup on it.
    public var isThere: Bool { var s = stat(); return answers && (fstatat(root, "keys", &s, AT_SYMLINK_NOFOLLOW) == 0 || fstatat(root, "keys-copy", &s, AT_SYMLINK_NOFOLLOW) == 0) }
    var answers: Bool {
        var s = stat(), f = statfs()
        guard fstat(root, &s) == 0, fstatfs(root, &f) == 0 else { return false }
        // From the disk, not from what macOS still remembers of it
        let d = openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard d >= 0 else { return false }
        close(d)
        return true
    }
    public var free: Int64? { var f = statfs(); return fstatfs(root, &f) == 0 ? Int64(f.f_bavail) * Int64(f.f_bsize) : nil }
    public var total: Int64? { var f = statfs(); return fstatfs(root, &f) == 0 ? Int64(f.f_blocks) * Int64(f.f_bsize) : nil }

    /// Turns a number of the system into words, and asks first whether the disk is there at all.
    func trouble(_ name: String, _ code: Int32) -> Trouble {
        if code == ENOSPC || code == EDQUOT { return .full }
        // A disk that went away answers with many different numbers, even “not a folder”
        if !isThere { return .gone }
        return .file(name, code)
    }

    // MARK: Names

    private static func isHex(_ s: some StringProtocol, _ n: Int) -> Bool { s.utf8.count == n && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func pack(_ name: String) -> String { "packs/\(name.prefix(2))/\(name).pack" }
    static func state(_ name: String) -> String { "states/\(name).state" }
    /// The name in `packs/ab/<name>.pack` or `states/<name>.state`.
    static func bare(_ file: String, _ end: String) -> String? { file.hasSuffix(end) && isHex(file.dropLast(end.count), 64) ? String(file.dropLast(end.count)) : nil }
    /// Only names of exactly this form are ever deleted.
    static func isOurs(_ file: String) -> Bool {
        let f = file.hasSuffix(".part") ? String(file.dropLast(5)) : file, p = f.split(separator: "/", omittingEmptySubsequences: false)
        if p.count == 1 { return f == "lock" || (file != f && (f == "keys" || f == "keys-copy")) }
        if p.count == 2, p[0] == "states" { return bare(String(p[1]), ".state") != nil }
        if p.count == 3, p[0] == "packs", isHex(p[1], 2), let b = bare(String(p[2]), ".pack") { return b.hasPrefix(p[1]) }
        return false
    }

    // MARK: Reading

    /// The names in a folder of the backup; empty when there is no such folder.
    func list(_ folder: String) throws -> [String] {
        let fd = openat(root, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { let e = errno; if e == ENOENT, isThere { return [] }; throw trouble(folder, e) }
        do { return try names(in: fd) } catch let e as Failed { throw trouble(folder, e.code) }
    }
    struct Failed: Error { let code: Int32 }
    /// The size of a normal file, or nil when there is none.
    func size(_ file: String) throws -> Int64? {
        var s = stat()
        guard fstatat(root, file, &s, AT_SYMLINK_NOFOLLOW) == 0 else { let e = errno; if e == ENOENT, isThere { return nil }; throw trouble(file, e) }
        return s.st_mode & S_IFMT == S_IFREG ? s.st_size : nil
    }
    func changed(_ file: String) -> Time? { var s = stat(); return fstatat(root, file, &s, AT_SYMLINK_NOFOLLOW) == 0 ? Time(s.st_mtimespec) : nil }

    /// A file opened for reading, from the disk and not from memory as far as macOS allows.
    final class In {
        let fd: Int32, name: String, size: Int64
        private let place: Place
        init(_ p: Place, _ name: String) throws {
            (place, self.name) = (p, name)
            fd = openat(p.root, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { let e = errno; throw e == ENOENT && p.isThere ? Trouble.missing(name) : p.trouble(name, e) }
            _ = fcntl(fd, F_NOCACHE, 1)
            var s = stat()
            guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { close(fd); throw Trouble.damaged(name) }
            size = s.st_size
        }
        deinit { close(fd) }
        /// Exactly `count` bytes. Too few of them, or a bad spot on the disk, is damage; a disk that went away is not.
        func read(_ count: Int, at: Int64) throws -> Data {
            guard count >= 0, at >= 0, at + Int64(count) <= size else { throw Trouble.damaged(name) }
            var d = Data(count: count), done = 0
            while done < count {
                let n = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, count - done, at + Int64(done)) }
                if n < 0 {
                    let e = errno
                    if e == EINTR { continue }
                    if !place.isThere { throw Trouble.gone }
                    throw e == EIO ? Trouble.damaged(name) : Trouble.file(name, e)
                }
                if n == 0 { throw Trouble.damaged(name) }
                done += n
            }
            return d
        }
    }
    func read(_ name: String, most: Int64 = 1 << 31) throws -> Data {
        let f = try In(self, name)
        guard f.size <= most else { throw Trouble.damaged(name) }
        return try f.read(Int(f.size), at: 0)
    }

    // MARK: Writing

    private func step(_ s: Step) throws { try before?(s) }

    /// A new file. It has the name with `.part` until all of it is on the disk.
    final class Out {
        private let fd: Int32, place: Place
        let name: String
        private(set) var size: Int64 = 0
        private var isOpen = true
        init(_ p: Place, _ name: String) throws {
            (place, self.name) = (p, name)
            try p.step(.create(name + ".part"))
            fd = openat(p.root, name + ".part", O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw p.trouble(name, errno) }
            _ = fcntl(fd, F_NOCACHE, 1)
        }
        deinit { if isOpen { close(fd) } }
        func write(_ d: Data) throws {
            try place.step(.write(name + ".part", d.count))
            var done = 0
            while done < d.count {
                let n = d.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + done, d.count - done) }
                if n < 0 { let e = errno; if e == EINTR { continue }; throw place.trouble(name, e) }
                done += n
            }
            size += Int64(d.count)
        }
        /// On the disk, and only then under its real name.
        func finish() throws {
            try place.step(.flush(name + ".part"))
            try place.flush(fd, name)
            isOpen = false
            guard close(fd) == 0 else { throw place.trouble(name, errno) }
            try place.rename(name + ".part", name)
        }
        /// Takes the unfinished file away again, as far as that is possible.
        func drop() {
            if isOpen { isOpen = false; close(fd) }
            try? place.remove(name + ".part")
        }
    }
    func write(_ d: Data, to name: String) throws {
        let o = try Out(self, name)
        do { try o.write(d); try o.finish() } catch { o.drop(); throw error }
    }
    private func flush(_ fd: Int32, _ name: String) throws {
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        let e = errno
        // Some servers and disks cannot do that
        if [ENOTSUP, EINVAL, ENOTTY, EOPNOTSUPP, ENODEV].contains(e), fsync(fd) == 0 { return }
        throw trouble(name, errno == 0 ? e : errno)
    }
    private func rename(_ from: String, _ to: String) throws {
        try step(.rename(from, to))
        guard renameat(root, from, root, to) == 0 else { throw trouble(to, errno) }
        try flushFolder(to.contains("/") ? (to as NSString).deletingLastPathComponent : ".")
    }
    func flushFolder(_ folder: String) throws {
        try step(.flushFolder(folder))
        let fd = openat(root, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw trouble(folder, errno) }
        defer { close(fd) }
        if fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 { return }
        // Servers and FAT disks have no such thing for folders
        let e = errno
        if ![ENOTSUP, EINVAL, ENOTTY, EOPNOTSUPP, EACCES, EPERM, EBADF].contains(e) || !isThere { throw trouble(folder, e) }
    }
    func makeFolder(_ name: String) throws {
        var s = stat()
        if fstatat(root, name, &s, AT_SYMLINK_NOFOLLOW) == 0 { if s.st_mode & S_IFMT == S_IFDIR { return }; throw Trouble.damaged(name) }
        try step(.makeFolder(name))
        guard mkdirat(root, name, 0o700) == 0 || errno == EEXIST else { throw trouble(name, errno) }
        try flushFolder(name.contains("/") ? (name as NSString).deletingLastPathComponent : ".")
    }
    /// Deletes one file of the app. Everything else is refused.
    func remove(_ name: String) throws {
        precondition(Self.isOurs(name), "Not a file of the app")
        var s = stat()
        guard fstatat(root, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else { if errno == ENOENT, isThere { return }; throw trouble(name, errno) }
        guard s.st_mode & S_IFMT == S_IFREG else { throw Trouble.damaged(name) }
        try step(.remove(name))
        guard unlinkat(root, name, 0) == 0 || errno == ENOENT else { throw trouble(name, errno) }
    }
}

/// All names in an open folder, which is closed afterwards. Throws when the list is not whole.
func names(in fd: Int32) throws -> [String] { try rawNames(in: fd).compactMap { String(data: $0, encoding: .utf8) } }
func rawNames(in fd: Int32) throws -> [Data] {
    guard let d = fdopendir(fd) else { let e = errno; close(fd); throw Place.Failed(code: e) }
    defer { closedir(d) }
    var out: [Data] = []
    while true {
        errno = 0
        guard let e = readdir(d) else { if errno != 0 { throw Place.Failed(code: errno) }; return out }
        // The system gives only as much room as the name needs, so the name is taken from its place and not from a whole `dirent`
        let name = Data(bytes: UnsafeRawPointer(e) + MemoryLayout<dirent>.offset(of: \.d_name)!, count: Int(e.pointee.d_namlen))
        if name != Data([46]), name != Data([46, 46]) { out.append(name) }
    }
}
