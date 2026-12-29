import CommonCrypto
import CryptoKit
import Foundation

/// The keys that come from the main key. See “Encryption” in docs/design.md.
public struct Keys: Sendable {
    let main: SymmetricKey
    let blockID, pack, state, cache: SymmetricKey
    init(main: SymmetricKey) {
        self.main = main
        func part(_ what: String) -> SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: main, info: Data("novrin-backup/1/\(what)".utf8), outputByteCount: 32) }
        (blockID, pack, state, cache) = (part("block-id"), part("pack"), part("state"), part("cache"))
    }
    func id(of plain: Data) -> BlockID { BlockID(Data(HMAC<SHA256>.authenticationCode(for: plain, using: blockID))) }
}

/// Seals the parts of one file. Every file has its own salt and so its own key; inside it the nonces are counted.
struct FileKey {
    let salt: Data
    private let key: SymmetricKey
    private let about: Data
    init(_ from: SymmetricKey, salt: Data, about: String) {
        self.salt = salt
        self.about = Data(about.utf8)
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: from, salt: salt, info: Data("novrin-backup/1/file".utf8), outputByteCount: 32)
    }
    private func nonce(_ part: UInt32, _ n: UInt64) -> AES.GCM.Nonce {
        var w = Writer()
        w.number(part)
        w.number(n)
        return try! AES.GCM.Nonce(data: w.data)
    }
    /// `part` and `n` must never come twice for one file.
    func seal(_ plain: Data, part: UInt32 = 0, _ n: UInt64) throws -> Data {
        let b = try AES.GCM.seal(plain, using: key, nonce: nonce(part, n), authenticating: about)
        return b.ciphertext + b.tag
    }
    /// nil when a single bit is not as it was written.
    func open(_ sealed: Data, part: UInt32 = 0, _ n: UInt64) -> Data? {
        guard sealed.count >= 16, let b = try? AES.GCM.SealedBox(nonce: nonce(part, n), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)) else { return nil }
        return try? AES.GCM.open(b, using: key, authenticating: about)
    }
}

/// The file `keys`: the main key, wrapped once with the password and, if wanted, once with the code of the recovery sheet.
struct KeyFile: Equatable {
    static let magic = Data("NVBKEYS1".utf8)
    /// For new backups. Old ones keep their own number.
    static let rounds: UInt32 = 1_000_000
    static let mostRounds: UInt32 = 100_000_000
    enum Kind: UInt8 { case password = 1, recovery = 2 }
    struct Slot: Equatable {
        var kind: UInt8, derivation: UInt32, rounds: UInt32, salt: Data, nonce: Data, wrapped: Data
        /// What the wrapping also protects.
        var head: Data { var w = Writer(); w.u8(kind); w.number(derivation); w.number(rounds); w.raw(salt); return w.data }
    }
    let id: Data
    private(set) var slots: [Slot] = []

    init(id: Data = .random(16)) { self.id = id }

    init(_ d: Data) throws {
        guard d.count >= 8, d.prefix(7) == Self.magic.prefix(7) else { throw Trouble.damagedKeys }
        guard d.count > 57, Data(SHA256.hash(data: d.dropLast(32))) == d.suffix(32) else { throw Trouble.damagedKeys }
        guard d.prefix(8) == Self.magic else { throw Trouble.newerFormat }
        var r = Reader(d.dropFirst(8).dropLast(32))
        do {
            id = try r.raw(16)
            for _ in 0..<(try r.u8()) {
                slots.append(Slot(kind: try r.u8(), derivation: try r.number(UInt32.self), rounds: try r.number(UInt32.self), salt: try r.raw(32), nonce: try r.raw(12), wrapped: try r.raw(48)))
            }
            guard r.left == 0 else { throw Trouble.damagedKeys }
        } catch { throw Trouble.damagedKeys }
    }

    var data: Data {
        var w = Writer()
        w.raw(Self.magic)
        w.raw(id)
        w.u8(UInt8(slots.count))
        for s in slots { w.raw(s.head); w.raw(s.nonce); w.raw(s.wrapped) }
        return w.data + Data(SHA256.hash(data: w.data))
    }

    /// Adds a slot; the ones that are there keep working until `keep` is called.
    mutating func add(_ kind: Kind, _ secret: String, main: SymmetricKey, rounds: UInt32) throws {
        var s = Slot(kind: kind.rawValue, derivation: 1, rounds: rounds, salt: .random(32), nonce: Data(), wrapped: Data())
        let b = try AES.GCM.seal(main.withUnsafeBytes { Data($0) }, using: Self.derive(secret, salt: s.salt, rounds: rounds), authenticating: Self.magic + id + s.head)
        (s.nonce, s.wrapped) = (Data(b.nonce), b.ciphertext + b.tag)
        // Codes that were shown but never confirmed do not pile up; the oldest is the one that was
        let same = slots.filter { $0.kind == kind.rawValue }
        if same.count >= 8 { slots.removeAll { $0.kind == kind.rawValue && $0 != same[0] } }
        slots.append(s)
    }
    /// Leaves only this slot of its kind.
    mutating func keep(_ s: Slot) { slots.removeAll { $0.kind == s.kind && $0 != s } }

    func open(_ kind: Kind, _ secret: String) throws -> SymmetricKey? { try find(kind, secret)?.main }
    /// The slot that this secret opens, and what is in it.
    func find(_ kind: Kind, _ secret: String) throws -> (slot: Slot, main: SymmetricKey)? {
        for s in slots where s.kind == kind.rawValue {
            guard s.derivation == 1, s.rounds <= Self.mostRounds else { throw Trouble.newerFormat }
            guard s.rounds > 0, let b = try? AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: s.nonce), ciphertext: s.wrapped.dropLast(16), tag: s.wrapped.suffix(16)) else { continue }
            if let k = try? AES.GCM.open(b, using: Self.derive(secret, salt: s.salt, rounds: s.rounds), authenticating: Self.magic + id + s.head) { return (s, SymmetricKey(data: k)) }
        }
        return nil
    }

    static func derive(_ secret: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
        // é typed as one sign or as two is the same password
        let word = Array(secret.precomposedStringWithCanonicalMapping.utf8).map { Int8(bitPattern: $0) }
        var out = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { s in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), word, word.count, s.bindMemory(to: UInt8.self).baseAddress, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), rounds, &out, out.count)
        }
        guard status == kCCSuccess else { throw Trouble.file("The password could not be worked out", EINVAL) }
        defer { _ = out.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        return SymmetricKey(data: out)
    }
}

/// The code on the recovery sheet.
public enum RecoveryCode {
    private static let letters = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static func text(_ d: Data, _ count: Int) -> String {
        String((0..<count).map { n in
            var v = 0
            for bit in n * 5..<n * 5 + 5 { v = v << 1 | Int(d[d.startIndex + bit / 8] >> (7 - bit % 8) & 1) }
            return letters[v]
        })
    }
    private static func check(_ code: String) -> String { text(Data(SHA256.hash(data: Data(code.utf8))), 4) }
    /// 160 bits by chance, as 32 letters.
    static func make() -> String { text(.random(20), 32) }
    /// As it is printed: nine groups of four, the last one only to notice mistakes.
    static func print(_ code: String) -> String {
        let all = Array(code + check(code))
        return stride(from: 0, to: all.count, by: 4).map { String(all[$0..<$0 + 4]) }.joined(separator: "-")
    }
    /// What the user typed, or nil when letters are wrong or missing.
    static func read(_ typed: String) -> String? {
        let all = typed.uppercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "–" }.map { c -> Character in c == "O" ? "0" : c == "I" || c == "L" ? "1" : c }
        guard all.count == 36, all.allSatisfy(letters.contains) else { return nil }
        let code = String(all.prefix(32))
        return String(all.suffix(4)) == check(code) ? code : nil
    }
}
