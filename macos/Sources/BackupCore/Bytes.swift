import Foundation

/// Writes the plain parts of the format. All numbers are little-endian.
struct Writer {
    private(set) var data = Data()
    mutating func u8(_ x: UInt8) { data.append(x) }
    mutating func number<T: FixedWidthInteger>(_ x: T) { withUnsafeBytes(of: x.littleEndian) { data.append(contentsOf: $0) } }
    mutating func raw(_ d: Data) { data.append(d) }
    mutating func bytes(_ d: Data) { number(UInt32(d.count)); data.append(d) }
    mutating func ids(_ all: [BlockID]) { number(UInt32(all.count)); for i in all { data.append(i.data) } }
    mutating func time(_ t: Time) { number(t.seconds); number(t.nanos) }
}

/// Reads them. Anything that does not fit throws; nothing is read beyond the end.
struct Reader {
    struct Short: Error {}
    private let data: Data
    private var at: Int
    init(_ d: Data) { data = d; at = d.startIndex }
    var left: Int { data.endIndex - at }
    mutating func raw(_ n: Int) throws -> Data {
        guard n >= 0, n <= left else { throw Short() }
        defer { at += n }
        return Data(data[at..<at + n])
    }
    mutating func u8() throws -> UInt8 { try number(UInt8.self) }
    mutating func number<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let n = MemoryLayout<T>.size
        guard n <= left else { throw Short() }
        defer { at += n }
        var x = T.zero
        _ = withUnsafeMutableBytes(of: &x) { data.copyBytes(to: $0, from: at..<at + n) }
        return T(littleEndian: x)
    }
    /// A count of things that take at least `size` bytes each, so that a wrong number cannot ask for all the memory.
    mutating func count(of size: Int) throws -> Int {
        let n = Int(try number(UInt32.self))
        guard n <= left / size else { throw Short() }
        return n
    }
    mutating func bytes() throws -> Data { try raw(try count(of: 1)) }
    mutating func ids() throws -> [BlockID] { try (0..<(try count(of: 32))).map { _ in BlockID(try raw(32)) } }
    mutating func time() throws -> Time { Time(seconds: try number(Int64.self), nanos: try number(UInt32.self)) }
}

/// The keyed fingerprint of a block.
public struct BlockID: Hashable, Sendable {
    let a, b, c, d: UInt64
    init(_ x: Data) {
        precondition(x.count == 32)
        (a, b, c, d) = x.withUnsafeBytes { p in (p.loadUnaligned(as: UInt64.self), p.loadUnaligned(fromByteOffset: 8, as: UInt64.self), p.loadUnaligned(fromByteOffset: 16, as: UInt64.self), p.loadUnaligned(fromByteOffset: 24, as: UInt64.self)) }
    }
    var data: Data { withUnsafeBytes(of: (a, b, c, d)) { Data($0) } }
    // It is chance already; the first part is enough to spread it
    public func hash(into h: inout Hasher) { h.combine(a) }
}

/// A time as the disk gives it, to the nanosecond.
public struct Time: Equatable, Sendable, Comparable {
    public var seconds: Int64, nanos: UInt32
    public init(seconds: Int64, nanos: UInt32) { (self.seconds, self.nanos) = (seconds, nanos) }
    init(_ t: timespec) { self.init(seconds: Int64(t.tv_sec), nanos: UInt32(clamping: t.tv_nsec)) }
    static let zero = Time(seconds: 0, nanos: 0)
    var spec: timespec { timespec(tv_sec: Int(seconds), tv_nsec: Int(nanos)) }
    public var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1e9) }
    public static func < (l: Time, r: Time) -> Bool { (l.seconds, l.nanos) < (r.seconds, r.nanos) }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init?(hex s: String) {
        let u = Array(s.utf8)
        guard u.count % 2 == 0 else { return nil }
        func v(_ c: UInt8) -> UInt8? { switch c { case 48...57: c - 48; case 97...102: c - 87; default: nil } }
        var out = Data(capacity: u.count / 2)
        for i in stride(from: 0, to: u.count, by: 2) { guard let h = v(u[i]), let l = v(u[i + 1]) else { return nil }; out.append(h << 4 | l) }
        self = out
    }
    static func random(_ n: Int) -> Data { var g = SystemRandomNumberGenerator(); return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) }) }
}
