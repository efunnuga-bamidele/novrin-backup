import Foundation

/// Brings files back into a folder. Never writes over anything.
public final class Restore {
    /// What happens with a file whose name is taken.
    public enum Clash: String, Sendable, CaseIterable, Identifiable { case keepBoth, leave, replace; public var id: String { rawValue } }
    public struct Item: Sendable, Equatable {
        public var entry: Entry
        /// Where it was; only for messages.
        public var path: String
        public init(_ entry: Entry, path: String) { (self.entry, self.path) = (entry, path) }
    }
    public struct Problem: Equatable, Sendable, Identifiable { public var path: String, words: String; public var id: String { path + words } }
    public struct Result: Equatable, Sendable {
        public var files = 0, folders = 0, bytes: UInt64 = 0
        /// Left as it was, because the name was taken.
        public var left = 0
        public var renamed: [String] = []
        /// Not brought back.
        public var failed: [Problem] = [], failedCount = 0
        /// Brought back, but not with all properties.
        public var partly: [Problem] = [], partlyCount = 0
        /// Files that belonged to somebody else and are now the user's.
        public var otherOwner = 0
        public var isStopped = false
        public var isWhole: Bool { failedCount == 0 && !isStopped }

        public var words: String {
            func n(_ x: Int, _ one: String, _ many: String) -> String { "\(x.formatted()) \(x == 1 ? one : many)" }
            var s = "\(n(files, "file", "files")) brought back (\(Int64(clamping: bytes).formatted(.byteCount(style: .file))))."
            if left > 0 { s += " \(n(left, "was", "were")) left out because the name was taken." }
            if !renamed.isEmpty { s += " \(n(renamed.count, "has", "have")) a new name because the old one was taken." }
            if failedCount > 0 { s += " \(n(failedCount, "file", "files")) could not be brought back." }
            if partlyCount > 0 { s += " \(n(partlyCount, "is", "are")) back without all properties." }
            if otherOwner > 0 { s += " \(n(otherOwner, "belonged", "belonged")) to another user and \(otherOwner == 1 ? "is" : "are") yours now." }
            if isStopped { s += " Stopped before the end." }
            return s
        }
    }

    private let repo: Repository, clash: Clash, discard: (URL) throws -> Void, watch: Watch, target: String
    private var r = Result(), progress = Progress(), told = Date.distantPast

    private init(_ repo: Repository, _ target: String, _ clash: Clash, _ discard: @escaping (URL) throws -> Void, _ watch: Watch) { (self.repo, self.target, self.clash, self.discard, self.watch) = (repo, target, clash, discard, watch) }

    /// Names in the target folder that are taken, with whether all of them are files.
    public static func taken(_ items: [Item], in target: String) -> [(name: String, isFile: Bool)] {
        items.compactMap { i in
            var s = stat()
            guard lstat((target as NSString).appendingPathComponent(i.entry.title), &s) == 0 else { return nil }
            return (i.entry.title, i.entry.kind != .folder && s.st_mode & S_IFMT != S_IFDIR)
        }
    }

    /// `discard` moves a replaced file to the Trash; when it throws nothing is replaced.
    public static func run(_ repo: Repository, _ items: [Item], to target: String, clash: Clash = .keepBoth, discard: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }, watch: Watch = Watch()) throws -> Result {
        let me = Restore(repo, target, clash, discard, watch), fd = Darwin.open(target, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Trouble.file("The folder cannot be opened", errno) }
        defer { close(fd) }
        // Never into a backup
        var at = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC), s = stat(), last: (dev_t, ino_t)?
        while at >= 0, fstat(at, &s) == 0 {
            if s.st_dev == repo.place.device, s.st_ino == repo.place.number { close(at); throw Trouble.file("The folder is inside the backup", EINVAL) }
            if let last, last == (s.st_dev, s.st_ino) { break }
            last = (s.st_dev, s.st_ino)
            let up = openat(at, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            close(at)
            at = up
        }
        if at >= 0 { close(at) }
        do { for i in items { try me.item(i.entry, i.path, in: fd, isTop: true) } } catch Trouble.stopped { me.r.isStopped = true }
        // Onto the disk; servers may not know this
        let e = sync_volume_np(target, SYNC_VOLUME_WAIT), code = e < 0 ? errno : e
        if [EIO, ENOSPC, EDQUOT].contains(code) { me.partly(target, "Perhaps not everything has reached the disk", code) }
        return me.r
    }

    private func tick(_ path: String) throws {
        try watch.check()
        if Date.now.timeIntervalSince(told) > 0.1 { told = .now; progress.at = path; watch.tell(progress) }
    }
    private func fail(_ path: String, _ words: String) { r.failedCount += 1; if r.failed.count < 2_000 { r.failed.append(Problem(path: path, words: words)) } }
    private func partly(_ path: String, _ what: String, _ code: Int32) { r.partlyCount += 1; if r.partly.count < 2_000 { r.partly.append(Problem(path: path, words: "\(what): \(String(cString: strerror(code)))")) } }

    static func other(_ name: Data, _ n: Int, _ word: String) -> Data {
        let s = String(decoding: name, as: UTF8.self) as NSString, ext = s.pathExtension, mark = n == 1 ? word : word.isEmpty ? "\(n)" : "\(word) \(n)"
        // “.zshrc” has no ending; a name that is no text keeps its bytes
        if Data((s as String).utf8) != name { return name + Data(" (\(mark))".utf8) }
        return Data((ext.isEmpty ? "\(s) (\(mark))" : "\(s.deletingPathExtension) (\(mark)).\(ext)").utf8)
    }

    /// Tries the name itself and then others until one is free. `make` returns 0 or the number of the error.
    private func place(_ name: Data, isTop: Bool, _ path: String, _ make: (Data) -> Int32) -> (Data?, Int32) {
        for n in 0..<1_000 {
            // Below a new folder a name can only be taken by one that differs in capitals
            let x = n == 0 ? name : isTop ? Self.other(name, n, "restored") : Self.other(name, n + 1, "")
            let e = make(x)
            if e == EEXIST || e == ENOTEMPTY { if n == 0, isTop, clash == .leave { return (nil, EEXIST) }; continue }
            if e != 0 { return (nil, e) }
            if n > 0 { r.renamed.append(path) }
            return (x, 0)
        }
        return (nil, EEXIST)
    }

    private func item(_ e: Entry, _ path: String, in folder: Int32, isTop: Bool) throws {
        try tick(path)
        switch e.kind {
        case .folder: try self.folder(e, path, in: folder, isTop)
        case .link: try link(e, path, in: folder, isTop)
        case .file: try file(e, path, in: folder, isTop)
        }
    }

    private func folder(_ e: Entry, _ path: String, in parent: Int32, _ isTop: Bool) throws {
        let (name, code) = place(e.name, isTop: isTop, path) { n in n.c { mkdirat(parent, $0, 0o700) } == 0 ? 0 : errno }
        guard let name else { if code == EEXIST { r.left += 1 } else { try full(code); fail(path, String(cString: strerror(code))) }; return }
        guard let fd = try? Original.open(parent, name, O_DIRECTORY | O_NOFOLLOW) else { return fail(path, "The new folder cannot be opened") }
        defer { close(fd) }
        r.folders += 1
        do {
            for c in try repo.listing(e) { try item(c, path + "/" + c.title, in: fd, isTop: false) }
        } catch let t as Trouble {
            switch t { case .damaged, .missing: fail(path, "What was in this folder cannot be read: its listing is damaged"); default: throw t }
        }
        try dress(e, fd, path)
        undress(e, fd, path)
    }

    private func link(_ e: Entry, _ path: String, in parent: Int32, _ isTop: Bool) throws {
        let (name, code) = place(e.name, isTop: isTop, path) { n in n.c { n in e.goesTo.c { symlinkat($0, parent, n) } } == 0 ? 0 : errno }
        guard let name else { if code == EEXIST { r.left += 1 } else { fail(path, String(cString: strerror(code))) }; return }
        r.files += 1
        guard let fd = try? Original.open(parent, name, O_SYMLINK) else { return }
        defer { close(fd) }
        for a in e.attributes { if let v = try value(a, path), a.name.c({ n in v.withUnsafeBytes { fsetxattr(fd, n, $0.baseAddress, v.count, 0, 0) } }) != 0, errno != ENOTSUP { partly(path, "Attribute", errno) } }
        _ = name.c { fchmodat(parent, $0, mode_t(e.mode & 0o777), AT_SYMLINK_NOFOLLOW) }
        times(e) { list, p, n in name.c { setattrlistat(parent, $0, list, p, n, UInt32(FSOPT_NOFOLLOW)) } }
        _ = fchflags(fd, e.flags)
    }

    private func file(_ e: Entry, _ path: String, in parent: Int32, _ isTop: Bool) throws {
        var there = stat()
        let isTaken = isTop && e.name.c { fstatat(parent, $0, &there, AT_SYMLINK_NOFOLLOW) } == 0
        if isTaken, clash == .leave { r.left += 1; return }
        let temp = Data(".novrin-restore-\(Data.random(8).hex)".utf8)
        let fd = temp.c { openat(parent, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard fd >= 0 else { let c = errno; try full(c); return fail(path, String(cString: strerror(c))) }
        var isOpen = true, isDone = false
        defer { if isOpen { close(fd) } }
        defer { if !isDone { _ = temp.c { unlinkat(parent, $0, 0) } } }

        var size: UInt64 = 0
        do {
            for id in e.content {
                try tick(path)
                let d = try repo.read(id)
                // Holes stay holes
                if d.count < 1 << 20 || d.contains(where: { $0 != 0 }) { let c = Self.write(d, fd, Int64(size)); if c != 0 { try full(c); return fail(path, String(cString: strerror(c))) } }
                size += UInt64(d.count)
                progress.bytes += UInt64(d.count)
            }
        } catch let t as Trouble {
            switch t { case .damaged, .missing: return fail(path, "Its content in the backup is damaged. It was not brought back."); default: throw t }
        }
        guard size == e.size else { return fail(path, "Its content in the backup is not whole. It was not brought back.") }
        if ftruncate(fd, off_t(size)) != 0 { let c = errno; try full(c); return fail(path, String(cString: strerror(c))) }
        try dress(e, fd, path)

        // Only the file that was there when the user chose to replace it. What came meanwhile stays, and this one gets another name
        var now = stat()
        if isTaken, clash == .replace, there.st_mode & S_IFMT != S_IFDIR, e.name.c({ fstatat(parent, $0, &now, AT_SYMLINK_NOFOLLOW) }) == 0, there.st_ino == now.st_ino, there.st_mode == now.st_mode, Original.isSame(there, now) {
            do { try discard(URL(fileURLWithPath: target).appendingPathComponent(e.title)) } catch { return fail(path, "The file that is there could not be moved to the Trash, so it was not replaced: \(error.localizedDescription)") }
        }
        let (name, code) = place(e.name, isTop: isTop, path) { n in Self.move(temp, n, parent) }
        guard name != nil else { if code == EEXIST { r.left += 1 } else { try full(code); fail(path, String(cString: strerror(code))) }; return }
        isDone = true
        // These can forbid the renaming, so they come after it
        undress(e, fd, path)
        isOpen = false
        // Some servers say only now that there was no room
        if close(fd) != 0 { return fail(path, "The file may not be whole where it is now: \(String(cString: strerror(errno)))") }
        r.files += 1
        r.bytes += size
        progress.files += 1
    }
    private func full(_ c: Int32) throws { if c == ENOSPC || c == EDQUOT { throw Trouble.file("There is no room left where the files should go", c) } }

    /// Gives the finished file its name only when nothing has it.
    static func move(_ from: Data, _ to: Data, _ folder: Int32) -> Int32 {
        if from.c({ f in to.c { renameatx_np(folder, f, folder, $0, UInt32(RENAME_EXCL)) } }) == 0 { return 0 }
        let e = errno
        guard e == ENOTSUP || e == EINVAL else { return e }
        // Some servers cannot do that in one step. An empty file made here holds the name, and is what gets replaced
        let hold = to.c { openat(folder, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard hold >= 0 else { return errno }
        close(hold)
        if from.c({ f in to.c { renameat(folder, f, folder, $0) } }) == 0 { return 0 }
        let f = errno
        _ = to.c { unlinkat(folder, $0, 0) }
        return f
    }
    private static func write(_ d: Data, _ fd: Int32, _ at: Int64) -> Int32 {
        var done = 0
        while done < d.count {
            let n = d.withUnsafeBytes { pwrite(fd, $0.baseAddress! + done, d.count - done, at + Int64(done)) }
            if n < 0 { if errno == EINTR { continue }; return errno }
            done += n
        }
        return 0
    }

    /// The content of an attribute, or nil when it is damaged.
    private func value(_ a: Entry.Attribute, _ path: String) throws -> Data? {
        switch a.value {
        case .here(let d): return d
        case .blocks(_, let ids):
            var v = Data()
            do { for i in ids { v.append(try repo.read(i)) } } catch let t as Trouble { switch t { case .damaged, .missing: partly(path, "Attribute “\(String(decoding: a.name, as: UTF8.self))” is damaged", EIO); return nil; default: throw t } }
            return v
        }
    }
    /// Attributes, owner, permissions, times.
    private func dress(_ e: Entry, _ fd: Int32, _ path: String) throws {
        for a in e.attributes {
            guard let v = try value(a, path) else { continue }
            if a.name.c({ n in v.withUnsafeBytes { fsetxattr(fd, n, $0.baseAddress, v.count, 0, 0) } }) != 0 { let c = errno; try full(c); partly(path, "Attribute “\(String(decoding: a.name, as: UTF8.self))”", c) }
        }
        var mode = e.mode & 0o7777, s = stat()
        if fstat(fd, &s) == 0, s.st_uid != e.owner || s.st_gid != e.group {
            if fchown(fd, e.owner, e.group) != 0 {
                if s.st_gid != e.group { _ = fchown(fd, uid_t.max, e.group) }
                // A program that ran as its owner must not suddenly run as somebody else
                _ = fstat(fd, &s)
                if s.st_uid != e.owner { mode &= ~UInt32(S_ISUID); r.otherOwner += 1 }
                if s.st_gid != e.group { mode &= ~UInt32(S_ISGID) }
            }
        }
        if fchmod(fd, mode_t(mode)) != 0, errno != ENOTSUP { partly(path, "Permissions", errno) }
        if times(e, { list, p, n in fsetattrlist(fd, list, p, n, 0) }) != 0, errno != ENOTSUP { partly(path, "Times", errno) }
    }
    @discardableResult private func times(_ e: Entry, _ set: (UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int) -> Int32) -> Int32 {
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(bitPattern: ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
        var both = (e.made.spec, e.changed.spec)
        return set(&list, &both, MemoryLayout.size(ofValue: both))
    }
    /// Access list and flags, which can forbid any further change.
    private func undress(_ e: Entry, _ fd: Int32, _ path: String) {
        if !e.access.isEmpty {
            if let a = e.access.c({ acl_from_text($0) }) {
                if acl_set_fd_np(fd, a, ACL_TYPE_EXTENDED) != 0 { partly(path, "Access list", errno) }
                acl_free(UnsafeMutableRawPointer(a))
            } else { partly(path, "Access list", errno) }
        }
        if e.flags != 0, fchflags(fd, e.flags) != 0 { partly(path, "Flags", errno) }
    }
}
