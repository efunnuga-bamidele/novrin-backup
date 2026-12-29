import Foundation

/// The file `lock` at the target: only one app writes or deletes at a time.
public final class Lock {
    private let place: Place, owner: String, token = Data.random(16).hex
    private var renewed = Date.distantPast
    static let patience = 3_600.0
    /// How long a lock of our own lasts without being renewed. Tests make it short.
    var rhythm = 60.0

    /// `owner` is a random name of this app on this Mac; an old lock of its own is taken over at once.
    public init(_ place: Place, owner: String) throws {
        (self.place, self.owner) = (place, owner)
        if let old = try? place.read("lock", most: 4_096), !String(decoding: old, as: UTF8.self).contains(" \(owner) ") {
            // The clock of the target decides, not the one of this Mac
            guard let then = place.changed("lock") else { throw Trouble.busy }
            let probe = try Place.Out(place, "lock")
            try probe.write(Data("NVBLOCK1".utf8))
            let now = place.changed("lock.part")
            probe.drop()
            guard let now, Double(now.seconds - then.seconds) > Self.patience else { throw Trouble.busy }
        } else if try place.size("lock") != nil, (try? place.read("lock", most: 4_096)) == nil { throw Trouble.busy }
        try write()
        try confirm()
    }
    private func write() throws { try place.write(Data("NVBLOCK1 \(owner) \(token) \n".utf8), to: "lock"); renewed = .now }
    /// Throws when somebody else has taken over.
    public func confirm() throws {
        guard let d = try? place.read("lock", most: 4_096), String(decoding: d, as: UTF8.self).contains(" \(token) ") else { throw place.isThere ? Trouble.busy : Trouble.gone }
    }
    /// A sign of life, now and then.
    func renew() throws { if Date.now.timeIntervalSince(renewed) > rhythm { try confirm(); try write() } }
    public func release() { if (try? confirm()) != nil { try? place.remove("lock") } }
}

/// Asked often while something long is going on.
public struct Watch: Sendable {
    public var isStopped: @Sendable () -> Bool
    public var tell: @Sendable (Progress) -> Void
    public init(isStopped: @escaping @Sendable () -> Bool = { false }, tell: @escaping @Sendable (Progress) -> Void = { _ in }) { (self.isStopped, self.tell) = (isStopped, tell) }
    func check() throws { if isStopped() { throw Trouble.stopped } }
}
public struct Progress: Equatable, Sendable {
    public var files = 0, bytes: UInt64 = 0, added: UInt64 = 0
    /// Of how many bytes, when that is known.
    public var ofBytes: UInt64?
    public var at = ""
    public init() {}
}
