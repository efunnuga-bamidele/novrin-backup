import Foundation

/// Makes one state of the picked folders.
public final class Backup {
    public struct Result: Sendable {
        public var state: Snapshot
        /// Files chosen by chance for the restore test, first those with new content.
        var sample: [Sample]
    }
    struct Sample: Sendable { var folder: Int, path: [Data], isNew: Bool }

    private let repo: Repository, lock: Lock, watch: Watch, thorough: Bool, leaveOut: Set<Data>
    private var state = Snapshot(), progress = Progress(), told = Date.distantPast
    private var newOnes: [Sample] = [], others: [Sample] = [], seen = (new: 0, others: 0)
    private var device = dev_t(), folder = 0, trail: [Data] = []
    static let sampleSize = 100
    /// Going down takes a little memory for each level.
    static let deepest = 1_000
    /// Tests change files between the readings.
    var whileReading: ((String) -> Void)?

    private init(_ r: Repository, _ l: Lock, _ leaveOut: [String], _ thorough: Bool, _ w: Watch) { (repo, lock, self.leaveOut, self.thorough, watch) = (r, l, Set(leaveOut.map { Data($0.utf8) }), thorough, w) }

    /// `folders` are real paths. The backup must have been refreshed. `thorough` reads every file, whether it looks changed or not.
    public static func run(_ repo: Repository, folders: [String], leaveOut: [String] = [], thorough: Bool = false, lock: Lock, watch: Watch = Watch()) throws -> Result {
        try run(repo, folders: folders, leaveOut: leaveOut, thorough: thorough, lock: lock, watch: watch, whileReading: nil)
    }
    static func run(_ repo: Repository, folders: [String], leaveOut: [String] = [], thorough: Bool = false, lock: Lock, watch: Watch = Watch(), whileReading: ((String) -> Void)?) throws -> Result {
        let b = Backup(repo, lock, leaveOut, thorough, watch)
        b.whileReading = whileReading
        return try b.run(folders)
    }

    private func run(_ folders: [String]) throws -> Result {
        try lock.confirm()
        try repo.removeParts()
        try repo.mendKeys()
        repo.beginCounting()
        do {
            for (n, f) in folders.enumerated() {
                folder = n
                try root(f)
            }
            guard !state.folders.isEmpty else { throw Trouble.noFolder }
            try repo.flush()
            // Somebody may have deleted packs, or taken over, while this was going on
            guard try repo.packsAreThere() else { throw Trouble.missing("files of the backup, deleted while it was running") }
            try lock.confirm()
            state.finished = .now
            state.added = repo.added
            let s = try repo.save(state)
            // The number of a folder in the state, not in the plan
            return Result(state: s, sample: newOnes + others)
        } catch { repo.dropUnfinished(); throw error }
    }

    private func note(_ path: Data, _ why: Omission.Reason, _ words: String = "") {
        state.noteCount += 1
        if state.notes.count < Snapshot.mostNotes { state.notes.append(Omission(path: String(decoding: path, as: UTF8.self), reason: why, words: words)) }
    }
    private func tick(_ path: Data) throws {
        try watch.check()
        if Date.now.timeIntervalSince(told) > 0.1 {
            told = .now
            progress.added = repo.added
            progress.at = String(decoding: path, as: UTF8.self)
            watch.tell(progress)
            try lock.renew()
        }
    }

    private func root(_ path: String) throws {
        let p = Data(path.utf8)
        func isThere() -> stat? { var s = stat(); return lstat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR ? s : nil }
        // What was counted so far, should this folder go away meanwhile
        let before = (state.files, state.bytes, state.notes, state.noteCount, newOnes, others)
        guard let s = isThere() else { return note(p, .noFolder) }
        device = s.st_dev
        folder = state.folders.count
        trail = []
        let last = repo.states.lazy.compactMap { $0.folders.first { $0.path == path }?.entry }.first
        do {
            let fd = try Original.open(AT_FDCWD, p, O_DIRECTORY | O_NOFOLLOW)
            let e = try contents(of: fd, p, Data((path as NSString).lastPathComponent.utf8), last)
            // Why it could not be read is noted already
            guard let e else { return }
            // A disk that was pulled out leaves folders that look empty
            guard let now = isThere(), now.st_ino == s.st_ino, now.st_dev == s.st_dev else {
                (state.files, state.bytes, state.notes, state.noteCount, newOnes, others) = before
                return note(p, .noFolder, "It went away while it was read")
            }
            state.folders.append(.init(path: path, entry: e))
        } catch let f as Original.Failed { note(p, f.reason == .notAllowed ? .notAllowed : .noFolder, f.words) }
    }

    /// Reads an open folder and closes it. nil when nothing in it could be read at all; that is noted.
    private func contents(of fd: Int32, _ path: Data, _ name: Data, _ last: Entry?) throws -> Entry? {
        defer { close(fd) }
        try tick(path)
        var s = stat()
        guard fstat(fd, &s) == 0 else { note(path, .unreadable, Original.Failed(code: errno).words); return nil }
        guard s.st_dev == device else { note(path, .otherDisk); return nil }
        guard trail.count < Self.deepest else { note(path, .unreadable, "Too many folders inside each other"); return nil }
        var e = Original.entry(.folder, name, s)
        let all: [Data]
        do {
            // A second handle, since reading the names closes it
            let d = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard d >= 0 else { throw Place.Failed(code: errno) }
            all = try rawNames(in: d)
        } catch let f as Place.Failed { let f = Original.Failed(code: f.code); note(path, f.reason, f.words); return nil }
        do { try about(fd, &e) } catch let f as Original.Failed { note(path, .unreadable, "Its properties: \(f.words)") }
        // Not found or damaged: then everything is read anew
        let old = last.flatMap { try? repo.listing($0) } ?? []
        var before: [Data: Entry] = [:]
        for o in old { before[o.name] = o }
        var entries: [Entry] = []
        for n in all.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            let p = path + [47] + n
            if leaveOut.contains(p) || Original.systemFolders.contains(n) { continue }
            trail.append(n)
            defer { trail.removeLast() }
            do {
                if let x = try item(fd, p, n, before[n]) { entries.append(x) }
            } catch let f as Original.Failed {
                // Deleted since the names were read: there is nothing to save
                if f.code != ENOENT { note(p, f.reason, f.words) }
            }
        }
        e.content = try repo.put(content: Listing.encode(entries), .listings)
        return e
    }

    private func item(_ parent: Int32, _ path: Data, _ name: Data, _ last: Entry?) throws -> Entry? {
        let s = try Original.look(parent, name)
        switch s.st_mode & S_IFMT {
        case S_IFDIR:
            if s.st_dev == repo.place.device, s.st_ino == repo.place.number { return nil }
            guard s.st_dev == device else { note(path, .otherDisk); return nil }
            guard s.st_flags & Original.dataless == 0 else { note(path, .inCloud); return nil }
            return try contents(of: try Original.open(parent, name, O_DIRECTORY | O_NOFOLLOW), path, name, last?.kind == .folder ? last : nil)
        case S_IFLNK:
            var e = Original.entry(.link, name, s)
            e.goesTo = try Original.target(parent, name)
            let fd = try Original.open(parent, name, O_SYMLINK)
            defer { close(fd) }
            try about(fd, &e)
            state.files += 1
            return e
        case S_IFREG:
            guard s.st_flags & Original.dataless == 0 else { note(path, .inCloud); return nil }
            return try file(parent, path, name, last)
        default:
            note(path, .special)
            return nil
        }
    }

    /// Attributes and access list.
    private func about(_ fd: Int32, _ e: inout Entry) throws {
        e.access = try Original.access(fd)
        e.attributes = try Original.attributes(fd).map { n, v in
            Entry.Attribute(name: n, value: v.count <= 4_096 ? .here(v) : .blocks(UInt64(v.count), try repo.put(content: v, .contents)))
        }
    }

    private func file(_ parent: Int32, _ path: Data, _ name: Data, _ last: Entry?) throws -> Entry? {
        let fd = try Original.open(parent, name, O_NOFOLLOW)
        defer { close(fd) }
        for turn in 1...3 {
            try tick(path)
            let begin = Time(seconds: Int64(Date.now.timeIntervalSince1970) - 3, nanos: 0), addedBefore = repo.added
            var s = stat(), after = stat()
            guard fstat(fd, &s) == 0 else { throw Original.Failed(code: errno) }
            guard s.st_mode & S_IFMT == S_IFREG else { note(path, .special); return nil }
            var e = Original.entry(.file, name, s)
            try about(fd, &e)
            var isWhole = true
            if !thorough, let last, last.marks.isEmpty, Original.isSame(last, s), last.content.allSatisfy(repo.has) {
                e.content = last.content
            } else { isWhole = try read(fd, path, &e) }
            whileReading?(String(decoding: path, as: UTF8.self))
            guard fstat(fd, &after) == 0 else { throw Original.Failed(code: errno) }
            if !isWhole || !Original.isSame(s, after) {
                if turn < 3 { usleep(50_000); continue }
                e.marks.insert(.mixed)
                note(path, .changing)
            }
            if e.changed >= begin || e.touched >= begin { e.marks.insert(.fresh) }
            state.files += 1
            state.bytes += e.size
            progress.files += 1
            keep(isNew: repo.added > addedBefore)
            return e
        }
        return nil
    }
    /// Reads as many bytes as the file had at the start. False when there were fewer.
    private func read(_ fd: Int32, _ path: Data, _ e: inout Entry) throws -> Bool {
        var left = e.size, all: UInt64 = 0
        while left > 0 {
            try tick(path)
            let want = Int(min(left, 1 << 20))
            var d = Data(count: want), got = 0
            while got < want {
                let n = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + got, want - got, off_t(all) + off_t(got)) }
                if n < 0 { if errno == EINTR { continue }; throw Original.Failed(code: errno) }
                if n == 0 { break }
                got += n
            }
            if got > 0 { e.content.append(try repo.put(got < want ? Data(d.prefix(got)) : d)) }
            left -= UInt64(got)
            all += UInt64(got)
            progress.bytes += UInt64(got)
            if got < want { e.size = all; return false }
        }
        return true
    }

    /// Every file has the same chance to be in the sample, however many come.
    private func keep(isNew: Bool) {
        let s = Sample(folder: folder, path: trail, isNew: isNew)
        if isNew { seen.new += 1; Self.draw(&newOnes, s, seen.new) } else { seen.others += 1; Self.draw(&others, s, seen.others) }
    }
    static func draw(_ all: inout [Sample], _ s: Sample, _ seen: Int) {
        if all.count < sampleSize { all.append(s) } else { let n = Int.random(in: 0..<seen); if n < sampleSize { all[n] = s } }
    }
}
