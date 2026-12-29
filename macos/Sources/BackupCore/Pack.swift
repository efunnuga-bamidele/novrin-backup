import Foundation

/// Packs: files at the target with many blocks. The layout is in docs/design.md.
enum Pack {
    static let magic = "NVBPACK1", end = Data("NVBPEND1".utf8)
    static let head: Int64 = 40, mostBlocks = 20_000
    enum Kind: UInt8 { case contents = 1, listings = 2 }
    struct Item: Equatable { var id: BlockID, length: UInt32 }
    struct Directory { var kind: UInt8, items: [Item]; var size: Int64 }

    final class Out {
        let name: String, kind: Kind
        private let key: FileKey, file: Place.Out
        private(set) var items: [Item] = []
        private(set) var size = Pack.head
        init(_ place: Place, _ keys: Keys, _ kind: Kind) throws {
            let salt = Data.random(32)
            (name, self.kind) = (salt.hex, kind)
            key = FileKey(keys.pack, salt: salt, about: Pack.magic)
            try place.makeFolder("packs/\(name.prefix(2))")
            file = try Place.Out(place, Place.pack(name))
            do { try file.write(Data(Pack.magic.utf8) + salt) } catch { file.drop(); throw error }
        }
        func isFull(_ most: Int64) -> Bool { size >= most || items.count >= Pack.mostBlocks }
        func add(_ id: BlockID, _ plain: Data) throws {
            let sealed = try key.seal(plain, UInt64(items.count))
            try file.write(sealed)
            items.append(Item(id: id, length: UInt32(plain.count)))
            size += Int64(sealed.count)
        }
        /// Writes the directory and brings all of it onto the disk.
        func finish() throws -> Directory {
            var w = Writer()
            w.u8(kind.rawValue)
            w.number(UInt32(items.count))
            for i in items { w.raw(i.id.data); w.number(i.length) }
            var tail = Writer()
            tail.raw(try key.seal(w.data, part: 1, 0))
            tail.number(UInt32(tail.data.count))
            tail.raw(Pack.end)
            try file.write(tail.data)
            try file.finish()
            return Directory(kind: kind.rawValue, items: items, size: size + Int64(tail.data.count))
        }
        func drop() { file.drop() }
    }

    /// Opens the directory of a pack. Throws `.damaged` when anything about it is not as it was written.
    static func directory(_ f: Place.In, _ name: String, _ keys: Keys) throws -> Directory {
        let bad = Trouble.damaged(f.name)
        guard f.size >= head + 12 + 21 else { throw bad }
        let first = try f.read(40, at: 0), tail = try f.read(12, at: f.size - 12)
        guard first.prefix(8) == Data(magic.utf8), first.suffix(32).hex == name, tail.suffix(8) == end else { throw bad }
        var t = Reader(tail)
        let n = Int64(try t.number(UInt32.self))
        guard n >= 21, n <= f.size - head - 12, n <= Int64(mostBlocks) * 36 + 21 else { throw bad }
        guard let plain = FileKey(keys.pack, salt: first.suffix(32), about: magic).open(try f.read(Int(n), at: f.size - 12 - n), part: 1, 0) else { throw bad }
        do {
            var r = Reader(plain)
            let kind = try r.u8()
            let items = try (0..<(try r.count(of: 36))).map { _ in Item(id: BlockID(try r.raw(32)), length: try r.number(UInt32.self)) }
            guard r.left == 0, items.allSatisfy({ $0.length <= 1 << 20 }), head + items.reduce(0, { $0 + Int64($1.length) + 16 }) + n + 12 == f.size else { throw bad }
            return Directory(kind: kind, items: items, size: f.size)
        } catch { throw bad }
    }
}
