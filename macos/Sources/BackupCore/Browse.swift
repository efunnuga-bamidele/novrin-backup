import Foundation

/// Looking around in the states.
public enum Browse {
    public struct Hit: Sendable, Equatable, Identifiable {
        public var entry: Entry, path: String, state: String, date: Date
        public var id: String { state + path }
    }
    /// What is in a folder: folders first, by name as the Finder sorts.
    public static func list(_ repo: Repository, _ e: Entry) throws -> [Entry] {
        try repo.listing(e).sorted { ($0.kind == .folder ? 0 : 1, $0) < ($1.kind == .folder ? 0 : 1, $1) }
    }
    static func plain(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }

    /// Files and folders whose name holds all the words. With several states, the newest state that has a file at this place counts.
    /// Folders that cannot be read are counted in `unread`.
    public static func search(_ repo: Repository, _ text: String, in states: [Snapshot], most: Int = 500, isStopped: () -> Bool = { false }) throws -> (hits: [Hit], hasMore: Bool, unread: Int) {
        let words = plain(text).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return ([], false, 0) }
        var hits: [Hit] = [], paths: Set<String> = [], done: Set<String> = [], unread = 0, hasMore = false
        func walk(_ e: Entry, _ path: String, _ s: Snapshot) throws {
            // The same folder at the same place in an older state has nothing new
            guard done.insert(path + "\u{0}" + e.content.map(\.data.hex).joined()).inserted else { return }
            if isStopped() { throw Trouble.stopped }
            let all: [Entry]
            do { all = try repo.listing(e) } catch let t as Trouble { switch t { case .damaged, .missing: unread += 1; return; default: throw t } }
            for c in all {
                let p = path + "/" + c.title, n = plain(c.title)
                if words.allSatisfy({ n.contains($0) }), paths.insert(p).inserted {
                    if hits.count < most { hits.append(Hit(entry: c, path: p, state: s.name, date: s.started)) } else { hasMore = true; return }
                }
                if c.kind == .folder { try walk(c, p, s) }
                if hasMore { return }
            }
        }
        for s in states.sorted(by: { $0.started > $1.started }) { for f in s.folders where !hasMore { try walk(f.entry, f.path, s) } }
        return (hits, hasMore, unread)
    }
}
extension Entry: Comparable { public static func < (a: Entry, b: Entry) -> Bool { a.title.localizedStandardCompare(b.title) == .orderedAscending } }
