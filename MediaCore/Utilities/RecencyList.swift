/// Keeps a capped dictionary's keys in the order they were last used, for stores (such as UserDefaults) that keep no order.
public enum RecencyList {
    /// Marks `key` as just used. `order` is oldest first; entries it does not list predate it and go first.
    /// Returns the new order and the keys to drop so at most `limit` remain.
    public static func touch(
        _ key: String, order: [String], existing: some Sequence<String>, limit: Int
    ) -> (order: [String], evicted: [String]) {
        var remaining = Set(existing)
        remaining.remove(key)
        var known: [String] = []
        for entry in order where remaining.remove(entry) != nil { known.append(entry) }
        let all = remaining.sorted() + known + [key]
        let overflow = max(0, all.count - max(limit, 1))
        return (Array(all.dropFirst(overflow)), Array(all.prefix(overflow)))
    }
}
