import Foundation
import GRDB

extension RickDatabase {
    /// Writes a consistent copy of the open database to `destination` with SQLite's online backup, so writes during the copy cannot tear it. O(database size). Blocks: call it off the main actor.
    public func copy(to destination: URL) throws {
        try writer.backup(to: DatabaseQueue(path: destination.path))
    }

    /// The same for the database file at `source` before Rick opens it, read-only and never migrated, so a copy taken ahead of an upgrade or a restore is the file as it was.
    public static func copy(at source: URL, to destination: URL) throws {
        var configuration = Configuration()
        configuration.readonly = true
        try DatabaseQueue(path: source.path, configuration: configuration).backup(to: DatabaseQueue(path: destination.path))
    }
}
