import Foundation

/// Does something with files on a thread of its own, with room for deep folders.
/// `Task.detached` has only as many threads as the Mac has cores: a server that does not answer would hold up everything else.
public func apart<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, any Error>) in
        let t = Thread { c.resume(with: Result { try body() }) }
        t.stackSize = 64 << 20
        t.qualityOfService = .utility
        t.start()
    }
}
