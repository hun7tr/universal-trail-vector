import Foundation

/// A mistake in how the tool was called. Reported with a hint to `--help`.
struct UsageError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Command-line arguments of one command: positional arguments, options with
/// a value (`--level 2` or `--level=2`) and flags without one (`--json`).
struct Arguments {
    private(set) var positional: [String] = []
    private(set) var values: [String: String] = [:]
    private(set) var flags: Set<String> = []

    /// `aliases` maps short options to long names, for example `["o": "output"]`.
    init(_ argv: [String], values valueOptions: Set<String>, flags flagOptions: Set<String> = [],
         aliases: [String: String] = [:]) throws
    {
        var i = 0
        var onlyPositional = false
        while i < argv.count {
            let arg = argv[i]
            i += 1
            if onlyPositional || arg == "-" || !arg.hasPrefix("-") {
                positional.append(arg)
                continue
            }
            if arg == "--" {
                onlyPositional = true
                continue
            }
            var name: String
            if arg.hasPrefix("--") {
                name = String(arg.dropFirst(2))
            } else {
                let short = String(arg.dropFirst())
                guard let long = aliases[short] else { throw UsageError("unknown option \(arg)") }
                name = long
            }
            var inlineValue: String?
            if let eq = name.firstIndex(of: "=") {
                inlineValue = String(name[name.index(after: eq)...])
                name = String(name[..<eq])
            }
            if flagOptions.contains(name) {
                guard inlineValue == nil else { throw UsageError("option --\(name) takes no value") }
                flags.insert(name)
            } else if valueOptions.contains(name) {
                if let v = inlineValue {
                    values[name] = v
                } else {
                    guard i < argv.count else { throw UsageError("option --\(name) needs a value") }
                    values[name] = argv[i]
                    i += 1
                }
            } else {
                throw UsageError("unknown option --\(name)")
            }
        }
    }

    func flag(_ name: String) -> Bool { flags.contains(name) }

    func string(_ name: String) -> String? { values[name] }

    func int(_ name: String, default fallback: Int, in range: ClosedRange<Int>? = nil) throws -> Int {
        guard let text = values[name] else { return fallback }
        guard let v = Int(text.trimmingCharacters(in: .whitespaces)) else {
            throw UsageError("--\(name) needs a whole number, not \"\(text)\"")
        }
        if let range, !range.contains(v) {
            throw UsageError("--\(name) must be \(range.lowerBound) to \(range.upperBound), not \(v)")
        }
        return v
    }

    func optionalInt(_ name: String, in range: ClosedRange<Int>? = nil) throws -> Int? {
        values[name] == nil ? nil : try int(name, default: 0, in: range)
    }

    func double(_ name: String, default fallback: Double, minimum: Double = 0) throws -> Double {
        guard let text = values[name] else { return fallback }
        guard let v = Double(text.trimmingCharacters(in: .whitespaces)), v.isFinite else {
            throw UsageError("--\(name) needs a number, not \"\(text)\"")
        }
        guard v >= minimum else { throw UsageError("--\(name) must be at least \(Text.meters(minimum)), not \(text)") }
        return v
    }

    func optionalDouble(_ name: String, minimum: Double = 0) throws -> Double? {
        values[name] == nil ? nil : try double(name, default: 0, minimum: minimum)
    }
}
