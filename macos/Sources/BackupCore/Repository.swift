import CryptoKit
import Foundation

/// A backup at the target that was opened with its password. For one thread at a time.
public final class Repository {
    struct Known { var kind: UInt8, items: [Pack.Item], size: Int64, bad: Set<Int32> = [] }
    /// Where a block lies.
    struct Spot { var pack: String, n: Int32, offset: Int64, length: UInt32 }

    public let place: Place
    public let id: Data
    public let keys: Keys
    /// A pack is closed at this size. Tests make it small, to have many.
    public var packSize: Int64 = 32 << 20
    private let cache: URL?
    private(set) var packs: [String: Known] = [:]
    /// Packs that are there but cannot be used at all.
    public private(set) var badPacks: Set<String> = []
    private var index: [BlockID: Int32] = [:]
    private var spots: [(pack: Int32, n: Int32, offset: UInt32, length: UInt32)] = []
    private var packNames: [String] = []
    /// Second and further places of a block.
    private var more: [BlockID: [Int32]] = [:]
    private(set) var snapshots: [String: Snapshot] = [:]
    /// States whose file is there but does not open.
    public private(set) var badStates: Set<String> = []
    private var open: [(name: String, file: Place.In, key: FileKey)] = []
    private var looked = Date.distantPast
    private var listings: [BlockID: [Entry]] = [:], listingCount = 0
    // Being written
    private var outs: [UInt8: Pack.Out] = [:]
    private var pending: Set<BlockID> = []
    private(set) var added: UInt64 = 0

    // MARK: Opening

    /// Makes a new backup in a folder of its own inside `parent`.
    public static func create(in parent: String, password: String, rounds: UInt32? = nil, cache: URL? = nil) throws -> Repository {
        let up = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard up >= 0 else { throw Trouble.file("The place cannot be opened", errno) }
        defer { close(up) }
        var name = "Novrin Backup", n = 1
        while mkdirat(up, name, 0o700) != 0 {
            let e = errno
            guard e == EEXIST, n < 1_000 else { throw e == ENOSPC ? Trouble.full : Trouble.file("The place does not take a new folder", e) }
            n += 1
            name = "Novrin Backup \(n)"
        }
        let place = try Place((parent as NSString).appendingPathComponent(name))
        try place.makeFolder("packs")
        try place.makeFolder("states")
        try place.write(Data(readMe.utf8), to: "READ ME.txt")
        let main = SymmetricKey(size: .bits256)
        var k = KeyFile()
        try k.add(.password, password, main: main, rounds: rounds ?? KeyFile.rounds)
        try place.write(k.data, to: "keys-copy")
        try place.write(k.data, to: "keys")
        // What is on the disk must open with what was typed, before anything relies on it
        let r = try open(place, password: password, cache: cache)
        try r.refresh()
        return r
    }
    static let readMe = """
    This folder is a backup made by Novrin Backup. Everything in it is encrypted.

    To get files out: open Novrin Backup, choose "Open an Existing Backup", pick this folder, and type its password or the code of its recovery sheet.
    Without the password or the code nobody can open it.

    Do not change, rename or delete single files in here. The folder as a whole can be moved or copied.
    How the files are built is written in docs/design.md of the app, so that other programs can read them too.

    """

    private static func keyFiles(_ place: Place) throws -> [KeyFile] {
        var all: [KeyFile] = [], trouble: Trouble?, seen = false
        for n in ["keys", "keys-copy"] {
            do { all.append(try KeyFile(try place.read(n, most: 1 << 16))) } catch Trouble.missing { } catch let e as Trouble {
                if e == .gone { if place.answers { continue }; throw e }
                seen = true
                if trouble != .newerFormat { trouble = e }
            }
        }
        if all.isEmpty { throw seen ? trouble! : Trouble.notABackup }
        return all
    }
    /// The number that names the backup at this place, without a password.
    public static func identity(_ place: Place) throws -> Data { try keyFiles(place)[0].id }

    public static func open(_ place: Place, password: String, cache: URL? = nil) throws -> Repository { try open(place, .password, password, cache) }
    public static func open(_ place: Place, code: String, cache: URL? = nil) throws -> Repository {
        guard let c = RecoveryCode.read(code) else { throw Trouble.wrongCode }
        do { return try open(place, .recovery, c, cache) } catch Trouble.wrongPassword { throw Trouble.wrongCode }
    }
    private static func open(_ place: Place, _ kind: KeyFile.Kind, _ secret: String, _ cache: URL?) throws -> Repository {
        var tried: [KeyFile] = []
        for k in try keyFiles(place) where !tried.contains(k) {
            tried.append(k)
            if let main = try k.open(kind, secret) { return Repository(place, k.id, Keys(main: main), cache) }
        }
        throw Trouble.wrongPassword
    }
    /// With keys that are already known, for the same backup only.
    public static func open(_ place: Place, keys: Keys, id: Data, cache: URL? = nil) throws -> Repository {
        guard try identity(place) == id else { throw Trouble.anotherBackup }
        return Repository(place, id, keys, cache)
    }
    private init(_ place: Place, _ id: Data, _ keys: Keys, _ cache: URL?) {
        (self.place, self.id, self.keys, self.cache) = (place, id, keys, cache)
        loadCache()
    }

    public enum Secret: Sendable { case password(String), code(String) }
    /// Another password. The main key stays, so nothing has to be written anew. When this throws, the old password still works.
    /// False when the new one works but the old one could not be taken away.
    @discardableResult public func change(from old: Secret, to new: String, rounds: UInt32? = nil) throws -> Bool {
        let s = try addSlot(.password, new, old, rounds)
        do { try keep(s); return true } catch { return false }
    }
    /// A new code for the recovery sheet. The one before opens the backup too until `confirm(code:)`: whatever happens before
    /// the user has the new sheet, the old one still works.
    public func makeCode(rounds: UInt32? = nil) throws -> String {
        let c = RecoveryCode.make()
        _ = try addSlot(.recovery, c, nil, rounds)
        return RecoveryCode.print(c)
    }
    /// The user has kept this code. All others stop working.
    public func confirm(code: String) throws {
        guard let c = RecoveryCode.read(code), let s = try Self.keyFiles(place)[0].find(.recovery, c)?.slot else { throw Trouble.wrongCode }
        try keep(s)
    }
    public func hasCode() throws -> Bool { try Self.keyFiles(place)[0].slots.contains { $0.kind == KeyFile.Kind.recovery.rawValue } }
    private func addSlot(_ kind: KeyFile.Kind, _ secret: String, _ old: Secret?, _ rounds: UInt32?) throws -> KeyFile.Slot {
        // After a crash between the two copies either may be the newer one. The first is always written first
        var k = try Self.keyFiles(place)[0]
        switch old {
        case .password(let p): guard try k.open(.password, p) != nil else { throw Trouble.wrongPassword }
        case .code(let c): guard let c = RecoveryCode.read(c), try k.open(.recovery, c) != nil else { throw Trouble.wrongCode }
        case nil: break
        }
        try k.add(kind, secret, main: keys.main, rounds: rounds ?? KeyFile.rounds)
        guard let s = k.slots.last, try k.open(kind, secret).map({ $0 == keys.main }) == true else { throw Trouble.damagedKeys }
        try write(k)
        return s
    }
    private func keep(_ s: KeyFile.Slot) throws {
        var k = try Self.keyFiles(place)[0]
        guard k.slots.contains(s) else { throw Trouble.damagedKeys }
        k.keep(s)
        try write(k)
    }
    private func write(_ k: KeyFile) throws {
        for n in ["keys", "keys-copy"] {
            try place.write(k.data, to: n)
            guard try place.read(n) == k.data else { throw Trouble.damaged(n) }
        }
    }
    /// Makes both copies of the keys equal again. Returns whether something was put right.
    @discardableResult func mendKeys() throws -> Bool {
        let good = try Self.keyFiles(place)[0].data
        var did = false
        for n in ["keys", "keys-copy"] where (try? place.read(n, most: 1 << 16)) != good { try place.write(good, to: n); did = true }
        return did
    }

    // MARK: What is there

    /// Something that was there is gone or damaged since the app last looked, so what files need has to be looked through.
    private(set) var hasLosses = false
    /// Looks at the target again: which packs and states are there. Reads only directories it does not know yet.
    public func refresh() throws {
        guard place.isThere else { throw Trouble.gone }
        var now: [String: Known] = [:]
        badPacks = []
        for sub in try place.list("packs").sorted() where sub.count == 2 {
            for f in try place.list("packs/\(sub)") {
                guard let name = Place.bare(f, ".pack"), name.hasPrefix(sub) else { continue }
                if let k = packs[name], try place.size(Place.pack(name)) == k.size { now[name] = k; continue }
                do {
                    let d = try Pack.directory(try Place.In(place, Place.pack(name)), name, keys)
                    now[name] = Known(kind: d.kind, items: d.items, size: d.size)
                } catch Trouble.damaged { badPacks.insert(name) } catch Trouble.missing { }
            }
        }
        // Packs that were known and are gone, or no longer open
        if !badPacks.isEmpty || packs.keys.contains(where: { now[$0] == nil }) { hasLosses = true }
        packs = now
        open = []
        build()
        var states: [String: Snapshot] = [:]
        badStates = []
        for f in try place.list("states") {
            guard let name = Place.bare(f, ".state") else { continue }
            do { states[name] = try readState(name) } catch Trouble.damaged { badStates.insert(name) } catch Trouble.missing { }
        }
        snapshots = states
        looked = .now
    }
    private func build() {
        (index, more, spots, packNames) = ([:], [:], [], [])
        for (name, k) in packs { note(name, k) }
    }
    private func note(_ name: String, _ k: Known) {
        let p = Int32(packNames.count)
        packNames.append(name)
        var at = Pack.head
        for (n, i) in k.items.enumerated() {
            if !k.bad.contains(Int32(n)) {
                let s = Int32(spots.count)
                spots.append((p, Int32(n), UInt32(at), i.length))
                if index[i.id] == nil { index[i.id] = s } else { more[i.id, default: []].append(s) }
            }
            at += Int64(i.length) + 16
        }
    }
    /// States from new to old.
    public var states: [Snapshot] { snapshots.values.sorted { ($0.started, $0.name) > ($1.started, $1.name) } }
    func readState(_ name: String) throws -> Snapshot {
        let file = Place.state(name), d = try place.read(file)
        guard d.count > 56, d.prefix(8) == Data("NVBSTAT1".utf8), d[8..<40].hex == name,
              let plain = FileKey(keys.state, salt: Data(d[8..<40]), about: "NVBSTAT1").open(Data(d.dropFirst(40)), 0) else { throw Trouble.damaged(file) }
        do { return try Snapshot(plain: plain, name: name) } catch { throw Trouble.damaged(file) }
    }
    func has(_ id: BlockID) -> Bool { index[id] != nil || pending.contains(id) }
    /// Whether a whole block of this ID is in a finished pack, as far as is known.
    func isStored(_ id: BlockID) -> Bool { index[id] != nil }
    public var size: Int64 { packs.values.reduce(0) { $0 + $1.size } }

    // MARK: Reading

    /// The plain content of a block, read from the target and compared with its fingerprint.
    func read(_ id: BlockID, again: Bool = true) throws -> Data {
        var damage: Trouble?
        for s in [index[id]].compactMap(\.self) + (more[id] ?? []) {
            let x = spots[Int(s)], name = packNames[Int(x.pack)]
            do {
                let (file, key) = try opened(name)
                guard let plain = key.open(try file.read(Int(x.length) + 16, at: Int64(x.offset)), UInt64(x.n)), keys.id(of: plain) == id else { throw Trouble.damaged(file.name) }
                return plain
            } catch let e as Trouble {
                switch e {
                case .damaged: damage = e; packs[name]?.bad.insert(x.n)
                case .missing: damage = damage ?? e
                default: throw e
                }
            }
        }
        // Marked as damaged earlier, perhaps because of a bad cable: it may read well now
        for (name, k) in packs where !k.bad.isEmpty {
            var at = Pack.head
            for (n, i) in k.items.enumerated() {
                if i.id == id, k.bad.contains(Int32(n)), let (file, key) = try? opened(name), let sealed = try? file.read(Int(i.length) + 16, at: at), let plain = key.open(sealed, UInt64(n)), keys.id(of: plain) == id {
                    packs[name]?.bad.remove(Int32(n))
                    return plain
                }
                at += Int64(i.length) + 16
            }
        }
        // Meanwhile it may have been written into another pack. Not looked up for each of many missing blocks
        if case .damaged = damage {} else if again, pending.isEmpty, Date.now.timeIntervalSince(looked) > 5 { try refresh(); if index[id] != nil { return try read(id, again: false) } }
        throw damage ?? Trouble.missing("a block of \(id.data.hex.prefix(12))")
    }
    private func opened(_ name: String) throws -> (Place.In, FileKey) {
        if let n = open.firstIndex(where: { $0.name == name }) { let x = open.remove(at: n); open.append(x); return (x.file, x.key) }
        let f = try Place.In(place, Place.pack(name)), x = (name: name, file: f, key: FileKey(keys.pack, salt: Data(hex: name)!, about: Pack.magic))
        if open.count >= 8 { open.removeFirst() }
        open.append(x)
        return (f, x.key)
    }
    /// The content of a folder. `fresh` reads it from the target even when it is still in memory.
    func listing(_ e: Entry, fresh: Bool = false) throws -> [Entry] {
        guard e.kind == .folder, let first = e.content.first else { throw Trouble.damaged("the listing of “\(e.title)”") }
        // The first block holds the count of entries, but two folders may still begin alike, so only short ones are kept
        if !fresh, e.content.count == 1, let l = listings[first] { return l }
        var d = Data()
        for i in e.content { d.append(try read(i)) }
        guard let l = try? Listing.decode(d) else { throw Trouble.damaged("the listing of “\(e.title)”") }
        if e.content.count == 1 {
            if listingCount > 200_000 { listings = [:]; listingCount = 0 }
            listings[first] = l
            listingCount += l.count + 1
        }
        return l
    }

    // MARK: Writing

    /// Stores a block if it is not there yet.
    func put(_ plain: Data, _ kind: Pack.Kind = .contents) throws -> BlockID {
        let id = keys.id(of: plain)
        if has(id) { return id }
        let out: Pack.Out
        if let o = outs[kind.rawValue] { out = o } else { out = try Pack.Out(place, keys, kind); outs[kind.rawValue] = out }
        try out.add(id, plain)
        pending.insert(id)
        added += UInt64(plain.count)
        if out.isFull(packSize) { try finish(kind.rawValue) }
        return id
    }
    /// Stores a block once more, in a new pack, because its old pack is to go.
    func putAgain(_ plain: Data, _ id: BlockID, _ kind: Pack.Kind) throws {
        guard !pending.contains(id) else { return }
        let out: Pack.Out
        if let o = outs[kind.rawValue] { out = o } else { out = try Pack.Out(place, keys, kind); outs[kind.rawValue] = out }
        try out.add(id, plain)
        pending.insert(id)
        if out.isFull(packSize) { try finish(kind.rawValue) }
    }
    /// Whether the block can be read from a pack other than these.
    func isWhole(_ id: BlockID, besides names: Set<String>) throws -> Bool {
        for s in [index[id]].compactMap(\.self) + (more[id] ?? []) {
            let x = spots[Int(s)], pack = packNames[Int(x.pack)]
            if names.contains(pack) { continue }
            do {
                let (file, key) = try opened(pack)
                if let plain = key.open(try file.read(Int(x.length) + 16, at: Int64(x.offset)), UInt64(x.n)), keys.id(of: plain) == id { return true }
            } catch Trouble.damaged { } catch Trouble.missing { }
        }
        return false
    }
    func isStored(all ids: [BlockID]) -> Bool { ids.allSatisfy(isStored) }
    func put(content d: Data, _ kind: Pack.Kind) throws -> [BlockID] {
        try stride(from: 0, to: d.count, by: 1 << 20).map { try put(Data(d[(d.startIndex + $0)..<min(d.endIndex, d.startIndex + $0 + 1 << 20)]), kind) }
    }
    private func finish(_ kind: UInt8) throws {
        guard let o = outs[kind] else { return }
        let d = try o.finish()
        outs[kind] = nil
        let k = Known(kind: d.kind, items: d.items, size: d.size)
        packs[o.name] = k
        note(o.name, k)
        for i in d.items { pending.remove(i.id) }
    }
    /// Everything put so far is on the disk.
    func flush() throws { for k in Array(outs.keys) { try finish(k) } }
    /// Gives up what was not finished.
    func dropUnfinished() { for o in outs.values { o.drop() }; outs = [:]; pending = [] }
    func beginCounting() { added = 0 }

    /// Writes a state. Everything it needs must be on the disk already.
    func save(_ s: Snapshot) throws -> Snapshot {
        precondition(outs.isEmpty && pending.isEmpty)
        let salt = Data.random(32)
        var s = s
        s.name = salt.hex
        let sealed = Data("NVBSTAT1".utf8) + salt + (try FileKey(keys.state, salt: salt, about: "NVBSTAT1").seal(s.plain, 0))
        try place.write(sealed, to: Place.state(s.name))
        snapshots[s.name] = try readState(s.name)
        return snapshots[s.name]!
    }
    /// Whether all packs that are known are really there, with their right size.
    func packsAreThere() throws -> Bool { try packs.allSatisfy { try place.size(Place.pack($0.key)) == $0.value.size } }
    /// States that were deleted here on purpose; all others that are no longer there are missing.
    private(set) var removed: Set<String> = []
    func remove(state: String) throws { removed.insert(state); try place.remove(Place.state(state)); snapshots[state] = nil; badStates.remove(state) }
    func remove(packs names: [String]) throws {
        defer { open = []; build() }
        for n in names { precondition(packs[n] != nil); try place.remove(Place.pack(n)); packs[n] = nil }
    }
    /// Unfinished files of an app that was stopped in the middle.
    func removeParts() throws {
        for f in ["keys.part", "keys-copy.part", "lock.part"] where try place.size(f) != nil { try place.remove(f) }
        for f in try place.list("states") where f.hasSuffix(".part") && Place.isOurs("states/\(f)") { try place.remove("states/\(f)") }
        for sub in try place.list("packs") where sub.count == 2 { for f in try place.list("packs/\(sub)") where f.hasSuffix(".part") && Place.isOurs("packs/\(sub)/\(f)") { try place.remove("packs/\(sub)/\(f)") } }
    }
    /// What reading the whole pack has shown; marks from before that were not confirmed go.
    func mark(_ pack: String, bad: [Int32]) { packs[pack]?.bad = Set(bad) }
    /// Damaged blocks and packs, needed or not.
    var spotsBad: Int { packs.values.reduce(badPacks.count) { $0 + $1.bad.count } }
    func markBad(wholePack name: String) { packs[name] = nil; badPacks.insert(name) }
    /// Takes note of blocks that were found damaged, so that they count as missing.
    func settle() { build(); listings = [:]; listingCount = 0 }

    // MARK: The copy of all directories in the app's own folder

    private func loadCache() {
        guard let cache, let d = try? Data(contentsOf: cache), d.count > 56, let plain = FileKey(keys.cache, salt: Data(d.prefix(32)), about: "NVBCACHE1").open(Data(d.dropFirst(32)), 0) else { return }
        var r = Reader(plain), all: [String: Known] = [:]
        do {
            for _ in 0..<(try r.count(of: 45)) {
                let name = try r.raw(32).hex, kind = try r.u8(), size = try r.number(Int64.self)
                let items = try (0..<(try r.count(of: 36))).map { _ in Pack.Item(id: BlockID(try r.raw(32)), length: try r.number(UInt32.self)) }
                all[name] = Known(kind: kind, items: items, size: size, bad: Set(try (0..<(try r.count(of: 4))).map { _ in try r.number(Int32.self) }))
            }
            packs = all
        } catch {}
    }
    public func saveCache() throws {
        guard let cache else { return }
        var w = Writer()
        w.number(UInt32(packs.count))
        for (name, k) in packs {
            w.raw(Data(hex: name)!); w.u8(k.kind); w.number(k.size); w.number(UInt32(k.items.count))
            for i in k.items { w.raw(i.id.data); w.number(i.length) }
            w.number(UInt32(k.bad.count))
            for b in k.bad.sorted() { w.number(b) }
        }
        let salt = Data.random(32)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try (salt + (try FileKey(keys.cache, salt: salt, about: "NVBCACHE1").seal(w.data, 0))).write(to: cache, options: .atomic)
    }
}
