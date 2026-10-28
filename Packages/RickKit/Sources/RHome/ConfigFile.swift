import Foundation
import Observation

/// A hand-editable JSON file mirrored into observable state.
/// An invalid edit keeps the last good value and sets `error`; the file itself is never overwritten while it is invalid.
@MainActor @Observable
public final class ConfigFile<Value: Equatable & Sendable> {
    public let url: URL
    public private(set) var value: Value
    public private(set) var error: String?
    /// Runs when an edit outside the app changes the value.
    @ObservationIgnored public var onChange: ((Value) -> Void)?
    @ObservationIgnored private let decode: @Sendable (Data) throws -> Value
    @ObservationIgnored private let encode: @Sendable (Value) throws -> Data
    @ObservationIgnored private var watcher: FileWatcher?

    public init(url: URL, fallback: Value, decode: @escaping @Sendable (Data) throws -> Value, encode: @escaping @Sendable (Value) throws -> Data) {
        self.url = url; value = fallback; self.decode = decode; self.encode = encode
    }

    public func start() {
        reload()
        if !FileManager.default.fileExists(atPath: url.path) {
            do { try write(value) } catch { RickLog.error("Could not create \(url.lastPathComponent): \(error.localizedDescription)") }
        }
        watcher = FileWatcher(url: url) { [weak self] in Task { @MainActor in self?.reload() } }
    }

    public func reload() {
        guard FileManager.default.fileExists(atPath: url.path) else { error = nil; return }
        do {
            let next = try decode(Data(contentsOf: url))
            error = nil
            if next != value { value = next; onChange?(next) }
        } catch {
            let message = "\(url.lastPathComponent) was not applied: \(Self.describe(error)). Rick is using the last valid version."
            if message != self.error { RickLog.error(message) }
            self.error = message
        }
    }

    public func update(_ change: (inout Value) -> Void) throws {
        reload()
        if let error { throw ConfigFileError(errorDescription: error) }
        var next = value
        change(&next)
        try write(next)
    }

    private func write(_ next: Value) throws {
        try encode(next).write(to: url, options: .atomic)
        value = next
    }

    private static func describe(_ error: any Error) -> String {
        let context: DecodingError.Context
        switch error as? DecodingError {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c): context = c
        default: return error.localizedDescription
        }
        let detail = ((context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String) ?? context.debugDescription
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? detail : "\(path): \(detail)"
    }
}

struct ConfigFileError: LocalizedError { let errorDescription: String? }
