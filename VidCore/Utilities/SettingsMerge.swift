import Foundation

enum SettingsMerge {
    /// Takes options still equal to `oldBase` from `newBase`; changed options are kept.
    /// Compares encoded form so all stored properties count; returns `current` on failure.
    static func merge<T: Codable & Equatable>(_ current: T, from oldBase: T, to newBase: T) -> T {
        guard oldBase != newBase, current != newBase else { return current }
        guard let currentFields = fields(of: current),
              let oldFields = fields(of: oldBase),
              let newFields = fields(of: newBase)
        else { return current }

        var merged = currentFields
        for key in Set(oldFields.keys).union(newFields.keys).union(currentFields.keys) {
            let oldValue = oldFields[key] ?? NSNull()
            let currentValue = currentFields[key] ?? NSNull()
            guard (currentValue as AnyObject).isEqual(oldValue) else { continue }
            merged[key] = newFields[key]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: merged),
              let decoded = try? JSONDecoder().decode(T.self, from: data)
        else { return current }
        return decoded
    }

    private static func fields<T: Encodable>(of value: T) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
