import AppKit
import RChat

struct DesktopKey: Sendable {
    let code: CGKeyCode
    let flags: CGEventFlags

    /// A key or a chord such as `cmd+shift+l`, `cmd+,` or `fn+f`: what `ComputerKeys` accepts, so the check and the keys the driver sends agree. A literal plus is spelled `plus`.
    static func parse(_ text: String) throws -> DesktopKey {
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, !key.isEmpty else { throw ChatError.invalidRequest("A key or key chord is required.") }
        do {
            let chord = try ComputerKeys.chord(key: key, modifiers: Array(parts.dropLast()))
            return DesktopKey(code: chord.code, flags: chord.flags)
        } catch let error as ComputerKeyError {
            throw ChatError.invalidRequest(error.message)
        }
    }
}
