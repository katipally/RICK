import Foundation
import os
import RHome
import RLink

/// The phones the Mac trusts, in `~/.rick/link/devices.json` (owner-only). Few entries, so every lookup is a scan.
final class LinkStore: Sendable {
    private let url: URL
    private let book: OSAllocatedUnfairLock<DeviceBook>
    let runs: RunKeys

    init(directory: URL) {
        url = directory.appendingPathComponent("devices.json")
        runs = RunKeys(directory: directory)
        book = OSAllocatedUnfairLock(initialState: (try? JSONDecoder().decode(DeviceBook.self, from: Data(contentsOf: url))) ?? DeviceBook())
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        save(book.withLock { $0 })
    }

    var macID: UUID { book.withLock { $0.macID } }
    var devices: [PairedDevice] { book.withLock { $0.devices } }
    func device(_ id: UUID) -> PairedDevice? { book.withLock { $0.device(id) } }

    /// Applies `change` and writes the book before returning, so a phone is never trusted in memory only.
    @discardableResult
    func update<T>(_ change: (inout DeviceBook) -> T) -> T {
        book.withLockUnchecked { current in
            let result = change(&current)
            save(current)
            return result
        }
    }

    private func save(_ value: DeviceBook) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        do {
            try data.write(to: url, options: .atomic)
            chmod(url.path, 0o600)
        } catch { RickLog.error("Could not save the paired phones: \(error.localizedDescription)") }
    }
}
