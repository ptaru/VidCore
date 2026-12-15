import CoreMedia

public extension String {
    /// The four-character code, or nil unless `utf8.count == 4`.
    var fourCharCode: FourCharCode? {
        guard utf8.count == 4 else { return nil }
        var result: FourCharCode = 0
        for char in utf8 {
            result = (result << 8) | FourCharCode(char)
        }
        return result
    }
}
