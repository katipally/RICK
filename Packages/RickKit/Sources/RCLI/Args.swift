import Foundation

/// A command line split into words and flags. Only the flags below exist, and there is no flag that skips an approval.
struct Args {
    static let switches: Set<String> = ["json", "stream-json", "no-wait", "unattended", "last", "allow", "deny", "follow", "help", "no-launch"]
    static let valued: Set<String> = ["since", "limit"]

    var words: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    struct Invalid: Error { let message: String }

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        while let word = rest.popFirst() {
            switch word {
            case "-h": flags.insert("help")
            case "-n": values["limit"] = try Self.value(of: "-n", &rest)
            case "-", "--": words.append(word)
            case _ where word.hasPrefix("--"):
                let name = String(word.dropFirst(2)), parts = name.split(separator: "=", maxSplits: 1).map(String.init)
                if Self.switches.contains(name) { flags.insert(name) }
                else if let key = parts.first, Self.valued.contains(key) { values[key] = parts.count == 2 ? parts[1] : try Self.value(of: word, &rest) }
                else { throw Invalid(message: "Unknown option \(word).") }
            default: words.append(word)
            }
        }
    }

    private static func value(of flag: String, _ rest: inout ArraySlice<String>) throws -> String {
        guard let value = rest.popFirst() else { throw Invalid(message: "\(flag) needs a value.") }
        return value
    }

    func number(_ key: String) throws -> Int? {
        guard let text = values[key] else { return nil }
        guard let value = Int(text), value >= 0 else { throw Invalid(message: "--\(key) needs a whole number.") }
        return value
    }
}
