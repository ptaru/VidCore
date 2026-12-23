import Foundation

/// Limit for any tick count or byte position, leaving headroom so sums of a few of them cannot overflow.
enum ISOTicks {
    static let limit: Int64 = 1 << 60

    static func advance(_ base: Int64, by step: Int64, count: Int = 1) throws -> Int64 {
        let (span, spanOverflow) = step.multipliedReportingOverflow(by: Int64(count))
        let (end, endOverflow) = base.addingReportingOverflow(span)
        guard !spanOverflow, !endOverflow, base >= 0, end >= 0, end <= limit else {
            throw ISOBoxError.invalidBox("Sample table value out of range")
        }
        return end
    }

    static func checked(_ value: UInt64) throws -> Int64 {
        guard value <= UInt64(limit) else { throw ISOBoxError.invalidBox("Sample table value out of range") }
        return Int64(value)
    }
}

/// Run-length encoded column: an hour of PCM costs a few runs; incompressible columns fall back to a bounded array.
public struct ISORunColumn: RandomAccessCollection, Sendable, Equatable, ExpressibleByArrayLiteral {
    struct Run: Sendable {
        let first: Int
        let value: Int64
        var step: Int64
    }

    private enum Storage: Sendable {
        case dense([Int64])
        case runs([Run])
    }

    private let storage: Storage
    public let count: Int

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }

    public init<Values: Sequence>(_ values: Values) where Values.Element == Int64 {
        var builder = Builder()
        for value in values { builder.append(value) }
        self = builder.finish()
    }

    public init(repeating value: Int64, count: Int) {
        var builder = Builder()
        builder.append(value, count: count)
        self = builder.finish()
    }

    public init(arrayLiteral elements: Int64...) { self.init(elements) }

    init(denseValues: [Int64]) {
        self.storage = .dense(denseValues)
        self.count = denseValues.count
    }

    private init(storage: Storage, count: Int) {
        self.storage = storage
        self.count = count
    }

    public subscript(index: Int) -> Int64 {
        precondition(index >= 0 && index < count, "Sample index out of range")
        switch storage {
        case let .dense(values): return values[index]
        case let .runs(runs):
            let run = runs[Self.runIndex(containing: index, in: runs)]
            return run.value + run.step * Int64(index - run.first)
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.elementsEqual(rhs) }

    /// Calls `body` with each stretch of `range` that follows one arithmetic run; dense columns yield single values.
    func forEachRun(in range: Range<Int>, _ body: (_ range: Range<Int>, _ value: Int64, _ step: Int64) -> Bool) {
        guard !range.isEmpty else { return }
        switch storage {
        case let .dense(values):
            for index in range where !body(index..<(index + 1), values[index], 0) { return }
        case let .runs(runs):
            for index in Self.runIndex(containing: range.lowerBound, in: runs)..<runs.count {
                let run = runs[index]
                guard run.first < range.upperBound else { return }
                let end = index + 1 < runs.count ? runs[index + 1].first : count
                let clipped = Swift.max(run.first, range.lowerBound)..<Swift.min(end, range.upperBound)
                if !body(clipped, run.value + run.step * Int64(clipped.lowerBound - run.first), run.step) { return }
            }
        }
    }

    func isUniform(in range: Range<Int>) -> Bool {
        guard let firstIndex = range.first else { return true }
        switch storage {
        case let .dense(values):
            let expected = values[firstIndex]
            var index = firstIndex + 1
            while index < range.upperBound {
                if values[index] != expected { return false }
                index += 1
            }
            return true
        case .runs:
            var expected: Int64?
            var uniform = true
            forEachRun(in: range) { stretch, value, step in
                uniform = value == expected ?? value && (step == 0 || stretch.count == 1)
                expected = value
                return uniform
            }
            return uniform
        }
    }

    var isUniform: Bool { isUniform(in: 0..<count) }

    var isAllZero: Bool { isEmpty || (self[0] == 0 && isUniform) }

    var sum: Double {
        switch storage {
        case let .dense(values):
            var total = 0.0
            var index = 0
            while index < values.count {
                total += Double(values[index])
                index += 1
            }
            return total
        case .runs:
            var total = 0.0
            forEachRun(in: 0..<count) { range, value, step in
                let n = Double(range.count)
                total += Double(value) * n + Double(step) * n * (n - 1) / 2
                return true
            }
            return total
        }
    }

    public var total: Int64 { Int64(exactly: sum.rounded()) ?? .max }

    private static func runIndex(containing index: Int, in runs: [Run]) -> Int {
        var low = 0, high = runs.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if runs[mid].first <= index { low = mid } else { high = mid - 1 }
        }
        return low
    }

    struct Builder: Sendable {
        private var runs: [Run] = []
        private(set) var count = 0

        /// Callers must bound values with `ISOTicks` first.
        mutating func append(_ value: Int64, step: Int64 = 0, count added: Int = 1) {
            guard added > 0 else { return }
            defer { count += added }
            if let last = runs.last {
                let length = count - last.first
                if length == 1 {
                    let (delta, overflow) = value.subtractingReportingOverflow(last.value)
                    if !overflow, added == 1 || delta == step {
                        runs[runs.count - 1].step = delta
                        return
                    }
                } else if value == last.value + last.step * Int64(length), added == 1 || step == last.step {
                    return
                }
            }
            runs.append(Run(first: count, value: value, step: added == 1 ? 0 : step))
        }

        mutating func append(contentsOf column: ISORunColumn) {
            column.forEachRun(in: 0..<column.count) { range, value, step in
                append(value, step: step, count: range.count)
                return true
            }
        }

        func finish() -> ISORunColumn {
            // Beyond this many runs a plain array is smaller; its length is then bounded by the run count.
            guard runs.count > count / 4 else { return ISORunColumn(storage: .runs(runs), count: count) }
            var values: [Int64] = []
            values.reserveCapacity(count)
            for (index, run) in runs.enumerated() {
                let end = index + 1 < runs.count ? runs[index + 1].first : count
                for offset in 0..<(end - run.first) { values.append(run.value + run.step * Int64(offset)) }
            }
            return ISORunColumn(storage: .dense(values), count: count)
        }
    }
}
