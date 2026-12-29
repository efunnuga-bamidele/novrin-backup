import Foundation

/// A file, folder or link in a state.
public struct Entry: Equatable, Sendable {
    public enum Kind: UInt8, Sendable { case file = 1, folder = 2, link = 3 }
    public struct Marks: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// Changed while it was read; may be a mixture.
        public static let mixed = Marks(rawValue: 1)
        /// Was changed just before it was read. Some disks count in steps of two seconds, so the next backup reads it again.
        public static let fresh = Marks(rawValue: 2)
    }
    struct Attribute: Equatable, Sendable {
        enum Value: Equatable, Sendable { case here(Data), blocks(UInt64, [BlockID]) }
        var name: Data, value: Value
    }
    public var kind: Kind
    public var marks: Marks = []
    /// As on the disk.
    var name: Data
    var mode: UInt32 = 0, owner: UInt32 = 0, group: UInt32 = 0, flags: UInt32 = 0
    public var changed = Time.zero, made = Time.zero
    var touched = Time.zero
    var number: UInt64 = 0
    public var size: UInt64 = 0
    var content: [BlockID] = []
    var goesTo = Data()
    var access = Data()
    var attributes: [Attribute] = []

    init(kind: Kind, name: Data) { (self.kind, self.name) = (kind, name) }
    public var title: String { String(decoding: name, as: UTF8.self) }
    /// Every block this entry itself needs; for a folder those of its listing, not of what is in it.
    var needs: [BlockID] { content + attributes.flatMap { a -> [BlockID] in if case .blocks(_, let i) = a.value { return i }; return [] } }

    func write(to w: inout Writer) {
        var b = Writer()
        b.u8(kind.rawValue); b.u8(marks.rawValue); b.bytes(name)
        for x in [mode, owner, group, flags] { b.number(x) }
        for t in [changed, made, touched] { b.time(t) }
        b.number(number); b.number(size); b.ids(content); b.bytes(goesTo); b.bytes(access)
        b.number(UInt32(attributes.count))
        for a in attributes {
            b.bytes(a.name)
            switch a.value {
            case .here(let d): b.u8(0); b.bytes(d)
            case .blocks(let n, let i): b.u8(1); b.number(n); b.ids(i)
            }
        }
        w.bytes(b.data)
    }
    init(from r: inout Reader) throws {
        var b = Reader(try r.bytes())
        guard let k = Kind(rawValue: try b.u8()) else { throw Reader.Short() }
        kind = k
        marks = Marks(rawValue: try b.u8())
        name = try b.bytes()
        (mode, owner, group, flags) = (try b.number(UInt32.self), try b.number(UInt32.self), try b.number(UInt32.self), try b.number(UInt32.self))
        (changed, made, touched) = (try b.time(), try b.time(), try b.time())
        (number, size) = (try b.number(UInt64.self), try b.number(UInt64.self))
        content = try b.ids()
        goesTo = try b.bytes()
        access = try b.bytes()
        for _ in 0..<(try b.count(of: 9)) {
            let n = try b.bytes()
            switch try b.u8() {
            case 0: attributes.append(Attribute(name: n, value: .here(try b.bytes())))
            case 1: attributes.append(Attribute(name: n, value: .blocks(try b.number(UInt64.self), try b.ids())))
            default: throw Reader.Short()
            }
        }
        // A name that leads elsewhere must never reach the disk
        guard !name.isEmpty, name != Data([46]), name != Data([46, 46]), !name.contains(47), !name.contains(0) else { throw Reader.Short() }
        guard kind == .folder || content.count == Entry.blocks(size) else { throw Reader.Short() }
    }
    /// The number of blocks for so many bytes.
    static func blocks(_ size: UInt64) -> Int { Int((size >> 20) + (size & 0xFFFFF == 0 ? 0 : 1)) }
}

enum Listing {
    static func encode(_ all: [Entry]) -> Data {
        var w = Writer()
        w.u8(1)
        w.number(UInt32(all.count))
        for e in all { e.write(to: &w) }
        return w.data
    }
    static func decode(_ d: Data) throws -> [Entry] {
        var r = Reader(d)
        guard try r.u8() == 1 else { throw Reader.Short() }
        let all = try (0..<(try r.count(of: 4))).map { _ in try Entry(from: &r) }
        guard r.left == 0, zip(all, all.dropFirst()).allSatisfy({ $0.name.lexicographicallyPrecedes($1.name) }) else { throw Reader.Short() }
        return all
    }
}

/// Something that was not saved, or not well.
public struct Omission: Equatable, Sendable, Codable, Identifiable {
    public enum Reason: UInt8, Sendable, Codable, CaseIterable {
        case notAllowed = 1, inCloud, changing, unreadable, otherDisk, special, noFolder
        public var title: String {
            switch self {
            case .notAllowed: "macOS or the permissions do not allow reading"
            case .inCloud: "Only in iCloud, not on this Mac"
            case .changing: "Changed while it was read: saved, but the copy may be a mixture"
            case .unreadable: "Could not be read"
            case .otherDisk: "Another disk inside a folder"
            case .special: "Not a file, folder or link"
            case .noFolder: "The folder was not there"
            }
        }
    }
    public var path: String, reason: Reason, words: String
    public var id: String { path + "\u{0}\(reason.rawValue)" }
}

/// What the picked folders held at one time.
public struct Snapshot: Equatable, Sendable, Identifiable {
    public struct Folder: Equatable, Sendable { public var path: String; public var entry: Entry }
    /// The name of its file at the target.
    public internal(set) var name = ""
    public var started = Date.now, finished = Date.now
    public var files: UInt64 = 0, bytes: UInt64 = 0
    /// Bytes of new blocks.
    public var added: UInt64 = 0
    public var folders: [Folder] = []
    /// Not more than `mostNotes` are listed; `noteCount` is all of them.
    public var notes: [Omission] = [], noteCount: UInt32 = 0
    public var id: String { name }
    static let mostNotes = 20_000

    init() {}
    var plain: Data {
        var w = Writer()
        w.u8(1)
        w.number(Int64((started.timeIntervalSince1970 * 1_000).rounded())); w.number(Int64((finished.timeIntervalSince1970 * 1_000).rounded()))
        w.number(files); w.number(bytes); w.number(added)
        w.number(UInt32(folders.count))
        for f in folders { w.bytes(Data(f.path.utf8)); f.entry.write(to: &w) }
        w.number(noteCount); w.number(UInt32(notes.count))
        for n in notes { w.bytes(Data(n.path.utf8)); w.u8(n.reason.rawValue); w.bytes(Data(n.words.utf8)) }
        return w.data
    }
    init(plain: Data, name: String) throws {
        var r = Reader(plain)
        guard try r.u8() == 1 else { throw Reader.Short() }
        self.name = name
        started = Date(timeIntervalSince1970: Double(try r.number(Int64.self)) / 1_000)
        finished = Date(timeIntervalSince1970: Double(try r.number(Int64.self)) / 1_000)
        (files, bytes, added) = (try r.number(UInt64.self), try r.number(UInt64.self), try r.number(UInt64.self))
        for _ in 0..<(try r.count(of: 8)) { folders.append(Folder(path: String(decoding: try r.bytes(), as: UTF8.self), entry: try Entry(from: &r))) }
        noteCount = try r.number(UInt32.self)
        for _ in 0..<(try r.count(of: 9)) {
            let p = String(decoding: try r.bytes(), as: UTF8.self)
            guard let why = Omission.Reason(rawValue: try r.u8()) else { throw Reader.Short() }
            notes.append(Omission(path: p, reason: why, words: String(decoding: try r.bytes(), as: UTF8.self)))
        }
        guard r.left == 0, folders.allSatisfy({ $0.entry.kind == .folder }) else { throw Reader.Short() }
    }
}
