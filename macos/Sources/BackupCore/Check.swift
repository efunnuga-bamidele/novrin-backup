import Foundation

/// Reads the backup back and compares. The result says only what was really read.
public enum Check {
    public struct Affected: Codable, Equatable, Sendable, Identifiable {
        public var path: String, states: [Date]
        public var id: String { path }
    }
    public struct Result: Codable, Equatable, Sendable, Identifiable {
        public enum Kind: String, Codable, Sendable { case sample, everything }
        public var kind: Kind, date = Date.now, finished = Date.now
        /// Files read back; in the full test all different files of all states.
        public var files = 0, bytes: UInt64 = 0
        /// Compared byte for byte with the file on the Mac; the others with the fingerprint made when they were saved.
        public var withOriginal = 0
        /// Files in the state the sample was taken from.
        public var ofFiles: UInt64 = 0
        public var states = 0
        /// Files too large for a sample.
        public var tooLarge = 0
        public var isStopped = false
        /// Files that cannot be brought back, or not whole. `affectedCount` is all of them.
        public var affected: [Affected] = [], affectedCount = 0
        /// Files that look unchanged on the Mac but have another content there.
        public var different: [String] = []
        /// Damaged files with the keys; also in `others`.
        public var keyFiles: [String] = []
        /// Damage that is not in a file: a state, the keys.
        public var others: [String] = []
        /// Damaged places in the backup, whether a file needs them or not. Only the full test finds them.
        public var spots = 0
        public var isGood: Bool { affectedCount == 0 && different.isEmpty && others.isEmpty && spots == 0 }
        /// No damage, but not much was looked at either.
        public var saysLittle: Bool { isGood && (isStopped || kind == .sample && files == 0) }
        public var id: Date { date }
        init(_ k: Kind) { kind = k }

        public var words: String {
            func n(_ x: some BinaryInteger, _ one: String, _ many: String) -> String { "\(Int(x).formatted()) \(x == 1 ? one : many)" }
            let size = Int64(clamping: bytes).formatted(.byteCount(style: .file))
            var s: String
            switch kind {
            case .sample:
                s = files == 0 ? "No file was read back." : "\(n(files, "file", "files")) of \(ofFiles.formatted()) read back (\(size)). \(withOriginal == files ? (files == 1 ? "It was compared with the file on this Mac." : "All were compared with the files on this Mac.") : "\(withOriginal.formatted()) compared with the files on this Mac, \((files - withOriginal).formatted()) with the fingerprint made when they were saved.")"
                if tooLarge > 0 { s += " \(n(tooLarge, "file is", "files are")) too large for a sample and only in the full test." }
            case .everything:
                s = isStopped ? "\(size) read back before it was stopped." : "Everything in the backup was read back: \(n(states, "state", "states")), \(n(files, "file", "different files")), \(size)."
            }
            if isStopped { s += " Stopped before the end; the rest was not looked at." }
            if isGood { return s + (files > 0 || kind == .everything ? " No damage was found in it." : "") }
            if affectedCount > 0 { s += " \(n(affectedCount, "file cannot", "files cannot")) be brought back whole." }
            if spots > 0, affectedCount == 0 { s += " \(n(spots, "damaged place was", "damaged places were")) found. " + (isStopped ? "Which files need them is only known after the whole test." : "No file is lost by that, but the disk may be failing.") }
            if !different.isEmpty { s += " \(n(different.count, "file is", "files are")) not the same as on this Mac." }
            if !others.isEmpty { s += " " + others.joined(separator: " ") }
            return s
        }
    }

    static let budget: UInt64 = 512 << 20

    // MARK: Sample

    /// Reads files of one state back, each by its whole way from the state through the listings.
    static func sample(_ repo: Repository, _ state: Snapshot, _ picks: [Backup.Sample], watch: Watch = Watch()) throws -> Result {
        var r = Result(.sample), progress = Progress()
        r.states = 1
        r.ofFiles = state.files
        guard let s = try? repo.readState(state.name) else {
            if !repo.place.isThere { throw Trouble.gone }
            r.others.append("The state of \(state.started.formatted(date: .abbreviated, time: .shortened)) is damaged and does not open.")
            r.finished = .now
            return r
        }
        func fail(_ p: String) { r.affected.append(Affected(path: p, states: [s.started])); r.affectedCount += 1 }
        // Each listing is read from the target once in this test
        var read: [[BlockID]: [Entry]] = [:]
        func listing(_ e: Entry) throws -> [Entry] {
            if let l = read[e.content] { return l }
            let l = try repo.listing(e, fresh: true)
            read[e.content] = l
            return l
        }
        do {
            for pick in picks {
                try watch.check()
                guard s.folders.indices.contains(pick.folder), !pick.path.isEmpty else { continue }
                var e = s.folders[pick.folder].entry, path = Data(s.folders[pick.folder].path.utf8)
                do {
                    for name in pick.path {
                        guard let next = try listing(e).first(where: { $0.name == name }) else { throw Trouble.damaged("a listing") }
                        e = next
                        path += [47] + name
                    }
                } catch let t as Trouble { if try isDamage(t, repo) { fail(String(decoding: s.folders[pick.folder].path.utf8, as: UTF8.self) + "/" + pick.path.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/")); continue } }
                let title = String(decoding: path, as: UTF8.self)
                if e.size > budget || (r.files > 0 && r.bytes + e.size > budget) { if e.size > budget { r.tooLarge += 1 }; continue }
                progress.at = title
                watch.tell(progress)
                do {
                    switch try compare(repo, e, path, watch) {
                    case .original: r.withOriginal += 1; r.files += 1
                    case .fingerprint: r.files += 1
                    case .different: r.files += 1; r.different.append(title)
                    }
                    r.bytes += e.size
                } catch let t as Trouble { if try isDamage(t, repo) { fail(title) } }
                progress.files += 1
                progress.bytes = r.bytes
            }
        } catch Trouble.stopped { r.isStopped = true }
        repo.settle()
        r.finished = .now
        return r
    }
    private static func isDamage(_ t: Trouble, _ repo: Repository) throws -> Bool {
        switch t {
        case .damaged, .missing: true
        default: throw t
        }
    }
    private enum Match { case original, fingerprint, different }
    /// Reads all blocks of a file back; the file on the Mac is read beside it if it has not changed since.
    private static func compare(_ repo: Repository, _ e: Entry, _ path: Data, _ watch: Watch) throws -> Match {
        for case .blocks(let n, let ids) in e.attributes.map(\.value) { guard try ids.reduce(0, { $0 + UInt64(try repo.read($1).count) }) == n else { throw Trouble.damaged("an attribute") } }
        guard e.kind == .file else { return .fingerprint }
        var before = stat(), after = stat()
        var fd = e.marks.contains(.mixed) ? -1 : (try? Original.open(AT_FDCWD, path, O_NOFOLLOW)) ?? -1
        defer { if fd >= 0 { close(fd) } }
        if fd >= 0, fstat(fd, &before) != 0 || !Original.isSame(e, before) { close(fd); fd = -1 }
        var isEqual = true, size: UInt64 = 0
        for id in e.content {
            try watch.check()
            let d = try repo.read(id)
            size += UInt64(d.count)
            if fd >= 0, isEqual {
                var o = Data(count: d.count), got = 0
                while got < d.count {
                    let n = o.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, d.count - got) }
                    if n <= 0 { if n < 0, errno == EINTR { continue }; break }
                    got += n
                }
                isEqual = got == d.count && o == d
            }
        }
        guard size == e.size else { throw Trouble.damaged("“\(e.title)”") }
        guard fd >= 0 else { return .fingerprint }
        // Written to meanwhile: then there is nothing to compare with
        guard fstat(fd, &after) == 0, Original.isSame(before, after) else { return .fingerprint }
        return isEqual ? .original : .different
    }

    /// Files chosen by chance from a state, for a test without a backup before it.
    static func draw(_ repo: Repository, _ s: Snapshot, watch: Watch = Watch()) throws -> [Backup.Sample] {
        var out: [Backup.Sample] = [], seen = 0
        func walk(_ e: Entry, _ folder: Int, _ trail: [Data]) throws {
            try watch.check()
            // What cannot be listed goes into the sample itself, so that it is noticed there
            guard let all = try? repo.listing(e) else { if !repo.place.isThere { throw Trouble.gone }; out.insert(.init(folder: folder, path: trail + [Data("?".utf8)], isNew: false), at: 0); return }
            for c in all { if c.kind == .folder { try walk(c, folder, trail + [c.name]) } else { seen += 1; Backup.draw(&out, .init(folder: folder, path: trail + [c.name], isNew: false), seen) } }
        }
        for (n, f) in s.folders.enumerated() { try walk(f.entry, n, []) }
        return out
    }
    /// A sample from the newest state or, half of the time, from any older one.
    public static func sample(_ repo: Repository, watch: Watch = Watch()) throws -> Result {
        try repo.refresh()
        guard let s = Bool.random() ? repo.states.first : repo.states.randomElement() else { return Result(.sample) }
        return try sample(repo, s, try draw(repo, s, watch: watch), watch: watch)
    }
    /// The sample a backup has chosen while it was made.
    public static func sample(_ repo: Repository, after b: Backup.Result, watch: Watch = Watch()) throws -> Result { try sample(repo, b.state, b.sample, watch: watch) }

    // MARK: Everything

    /// Reads every byte of a pack. Returns the numbers of damaged blocks; throws `.damaged` when the pack as a whole is.
    static func pack(_ repo: Repository, _ name: String, watch: Watch, _ tell: (Int) throws -> Void) throws -> [Int32] {
        let f = try Place.In(repo.place, Place.pack(name)), d = try Pack.directory(f, name, repo.keys)
        let key = FileKey(repo.keys.pack, salt: Data(hex: name)!, about: Pack.magic)
        var at = Pack.head, bad: [Int32] = []
        for (n, i) in d.items.enumerated() {
            try watch.check()
            let isGood: Bool
            do { isGood = key.open(try f.read(Int(i.length) + 16, at: at), UInt64(n)).map { repo.keys.id(of: $0) == i.id } ?? false } catch Trouble.damaged { isGood = false }
            if !isGood { bad.append(Int32(n)) }
            at += Int64(i.length) + 16
            try tell(Int(i.length))
        }
        return bad
    }

    public static func everything(_ repo: Repository, watch: Watch = Watch()) throws -> Result {
        var r = Result(.everything), progress = Progress()
        try repo.refresh()
        progress.ofBytes = UInt64(repo.size)
        do {
            for n in ["keys", "keys-copy"] {
                if (try? KeyFile(try repo.place.read(n, most: 1 << 16))) == nil { if !repo.place.isThere { throw Trouble.gone }; r.others.append("The file “\(n)” is damaged; the other copy still works. The next backup mends it.") }
            }
            r.keyFiles = r.others
            for name in repo.packs.keys.sorted() {
                do {
                    repo.mark(name, bad: try pack(repo, name, watch: watch, { n in
                        r.bytes += UInt64(n)
                        progress.bytes += UInt64(n) + 16
                        watch.tell(progress)
                    }))
                } catch Trouble.damaged { repo.markBad(wholePack: name) } catch Trouble.missing { repo.markBad(wholePack: name) }
            }
            repo.settle()
            for s in repo.badStates.sorted() { r.others.append("A state is damaged and does not open (\(s.prefix(8))).") }
            r.states = repo.states.count
            let (all, bad, count) = try affected(repo, watch: watch)
            (r.files, r.affected, r.affectedCount) = (all, bad, count)
        } catch Trouble.stopped { r.isStopped = true; repo.settle() }
        r.spots = repo.spotsBad
        r.finished = .now
        return r
    }

    /// Goes through all states and names every file that needs a block that is damaged or missing.
    /// Also returns the number of different files.
    static func affected(_ repo: Repository, watch: Watch) throws -> (Int, [Affected], Int) {
        // Folders that are the same in many states are gone through once, but every state is named
        var done: [[BlockID]: [String]] = [:], files: Set<[BlockID]> = [], out: [String: [Date]] = [:], empty = 0
        func isWhole(_ e: Entry) -> Bool { e.needs.allSatisfy(repo.isStored) }
        func walk(_ e: Entry) throws -> [String] {
            if let bad = done[e.content] { return bad }
            try watch.check()
            var bad: [String] = []
            if let all = try? repo.listing(e, fresh: true) {
                for c in all {
                    if c.kind == .folder { bad += try walk(c).map { $0.isEmpty ? c.title : c.title + "/" + $0 } } else if c.content.isEmpty { empty += 1 } else { files.insert(c.content) }
                    if c.kind != .folder || !c.attributes.isEmpty, !isWhole(c), c.kind != .folder || repo.isStored(all: c.content) { bad.append(c.title) }
                }
            } else {
                if !repo.place.isThere { throw Trouble.gone }
                // The folder itself: nothing in it can be found
                bad = [""]
            }
            done[e.content] = bad
            return bad
        }
        for s in repo.states {
            for f in s.folders {
                if !isWhole(f.entry), repo.isStored(all: f.entry.content) { out[f.path, default: []].append(s.started) }
                for b in try walk(f.entry) { out[b.isEmpty ? f.path : f.path + "/" + b, default: []].append(s.started) }
            }
        }
        let all = out.map { Affected(path: $0.key, states: Array(Set($0.value)).sorted(by: >)) }.sorted { $0.path < $1.path }
        return (files.count + (empty > 0 ? 1 : 0), Array(all.prefix(2_000)), all.count)
    }
    /// The files that cannot be brought back, by what is known now, without reading contents.
    public static func known(_ repo: Repository, watch: Watch = Watch()) throws -> ([Affected], Int) { let x = try affected(repo, watch: watch); return (x.1, x.2) }
}
