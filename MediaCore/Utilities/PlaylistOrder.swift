import Foundation

/// Playlist ordering rules shared by Mac and iOS.
public enum PlaylistOrder {
    /// Finder-like sort ("Episode 2" before "Episode 10"), folder by folder.
    public static func natural(_ urls: [URL]) -> [URL] {
        urls.sorted { naturalPrecedes($0, $1) }
    }

    public static func naturalPrecedes(_ a: URL, _ b: URL) -> Bool {
        let left = a.standardizedFileURL.pathComponents
        let right = b.standardizedFileURL.pathComponents
        for index in 0..<min(left.count, right.count) where left[index] != right[index] {
            // A file sorts before a subfolder of the same folder.
            let leftIsFile = index == left.count - 1, rightIsFile = index == right.count - 1
            if leftIsFile != rightIsFile { return leftIsFile }
            return left[index].localizedStandardCompare(right[index]) == .orderedAscending
        }
        return left.count < right.count
    }

    /// Play order of `count` items starting with `first`, each once; `avoidingFirst` (if not `first`) is never
    /// second, so a reshuffle at a pass end does not repeat the item just played across the seam.
    public static func shuffled<G: RandomNumberGenerator>(
        count: Int, startingWith first: Int?, avoidingFirst previous: Int? = nil, using generator: inout G
    ) -> [Int] {
        guard count > 0 else { return [] }
        var rest = Array(0..<count)
        var order: [Int] = []
        if let first, rest.indices.contains(first) {
            rest.remove(at: first)
            order.append(first)
        }
        rest.shuffle(using: &generator)
        if order.isEmpty, let previous, rest.count > 1, rest.first == previous {
            rest.swapAt(0, Int.random(in: 1..<rest.count, using: &generator))
        }
        return order + rest
    }

    public static func shuffled(count: Int, startingWith first: Int?, avoidingFirst previous: Int? = nil) -> [Int] {
        var generator = SystemRandomNumberGenerator()
        return shuffled(count: count, startingWith: first, avoidingFirst: previous, using: &generator)
    }

    /// Readable title from file name (`The.Expanse.S01E04.mkv` → `The Expanse S01E04`); spaced names just
    /// lose extension.
    public static func displayTitle(forFileName name: String) -> String {
        let stem = (name as NSString).deletingPathExtension
        guard !stem.contains(" ") else { return stem }
        let separators = stem.filter { $0 == "." || $0 == "_" }.count
        guard separators >= 2 else { return stem }
        return stem.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Sample clips release folders carry beside the main file; skipped in "play next in folder".
    public static func isLikelySample(fileName: String, size: Int64?) -> Bool {
        let lower = (fileName as NSString).deletingPathExtension.lowercased()
        let tokens = lower.split { !$0.isLetter && !$0.isNumber }
        guard tokens.contains("sample") else { return false }
        return (size ?? 0) < 200_000_000
    }
}
