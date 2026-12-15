import Foundation

/// A usage mistake: printed with a hint to run `help`, exit status 2.
struct UsageError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// The arguments after the command, consumed as options are read. Options are
/// `--name value` or `--name=value`, except the `flags`, which take no value; anything
/// else is positional. `--` ends options.
struct Arguments {
    private var options: [(name: String, value: String?)] = []
    private(set) var positional: [String] = []

    init(_ arguments: [String], flags: Set<String>) {
        var index = arguments.startIndex
        var optionsEnded = false
        while index < arguments.endIndex {
            let argument = arguments[index]
            index += 1
            if optionsEnded || !argument.hasPrefix("-") || argument == "-" {
                positional.append(argument)
            } else if argument == "--" {
                optionsEnded = true
            } else if let equals = argument.firstIndex(of: "=") {
                options.append((Self.name(argument[..<equals]), String(argument[argument.index(after: equals)...])))
            } else {
                let name = Self.name(argument[...])
                if flags.contains(name) || index == arguments.endIndex {
                    options.append((name, nil))
                } else {
                    // The next argument is the value, even one starting with "-", like -0.1.
                    options.append((name, arguments[index]))
                    index += 1
                }
            }
        }
    }

    private static func name(_ argument: Substring) -> String {
        String(argument.drop { $0 == "-" })
    }

    /// Whether `name` (or an alias) was given as a flag; consumes it.
    mutating func flag(_ names: String...) -> Bool {
        let found = options.contains { names.contains($0.name) }
        options.removeAll { names.contains($0.name) }
        return found
    }

    /// Every value given for `name` (or an alias), in order; removes them.
    mutating func values(_ names: String...) throws -> [String] {
        var values: [String] = []
        var remaining: [(name: String, value: String?)] = []
        for option in options {
            guard names.contains(option.name) else {
                remaining.append(option)
                continue
            }
            if let value = option.value {
                values.append(value)
            } else {
                throw UsageError("--\(option.name) needs a value.")
            }
        }
        options = remaining
        return values
    }

    /// The last value given for `name` (or an alias); removes all of them.
    mutating func value(_ names: String...) throws -> String? {
        var values: [String] = []
        var remaining: [(name: String, value: String?)] = []
        for option in options {
            if names.contains(option.name) {
                guard let value = option.value else { throw UsageError("--\(option.name) needs a value.") }
                values.append(value)
            } else {
                remaining.append(option)
            }
        }
        options = remaining
        return values.last
    }

    mutating func value<T>(_ name: String, as parse: (String) -> T?, expected: String) throws -> T? {
        guard let text = try value(name) else { return nil }
        guard let parsed = parse(text) else { throw UsageError("--\(name) expects \(expected), not \"\(text)\".") }
        return parsed
    }

    /// The last value for `name` as a `T` raw value.
    mutating func choice<T: RawRepresentable & CaseIterable>(_ name: String, _: T.Type) throws -> T?
    where T.RawValue == String {
        guard let text = try value(name) else { return nil }
        guard let parsed = T(rawValue: text) else {
            let choices = T.allCases.map(\.rawValue).joined(separator: ", ")
            throw UsageError("--\(name) is one of \(choices); not \"\(text)\".")
        }
        return parsed
    }

    /// Fails on any option nothing asked for.
    func finish() throws {
        if let option = options.first { throw UsageError("Unknown option --\(option.name).") }
    }
}

extension Arguments {
    mutating func set<T: RawRepresentable & CaseIterable>(_ target: inout T, _ name: String) throws
    where T.RawValue == String {
        if let value = try choice(name, T.self) { target = value }
    }

    mutating func set(_ target: inout Double, _ name: String, range: ClosedRange<Double>? = nil) throws {
        guard let value = try value(name, as: Double.init, expected: "a number") else { return }
        if let range, !range.contains(value) {
            throw UsageError("--\(name) is from \(range.lowerBound) to \(range.upperBound).")
        }
        target = value
    }
}
