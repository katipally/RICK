import Foundation
import GRDB
import RHome

/// Moves the routines that are only rows into files, once. Safe to run again: a row that has a file is no longer a candidate, and a file that carries a row's id (written just before a crash) is adopted by the next reconcile.
/// Reminders, timers, follow-ups, goal routines routines marked `managed` (habits, demos) and a phone's new routine still waiting for its file are never candidates. Ids, runs, grants, the switch and the next time stay as they were.
enum RoutineFileMigration {
    private static let batch = 100

    /// Returns how many routines got a file. A routine whose file would not read back as the same routine stays a row, and is logged.
    /// O(candidates) writes in batches of `batch`, and one read of the first lines of each existing routine file.
    @discardableResult
    static func run(store: RoutineStore, database: RickDatabase, home: RickHome, system: TimeZone, now: Date) async throws -> Int {
        var taken = existingIDs(in: home.routines)
        var after = "", moved = 0
        while true {
            let cursor = after
            let ids = try await database.writer.shieldedRead { db in
                try String.fetchAll(db, sql: """
                    SELECT id FROM routines
                    WHERE action = 'prompt' AND task_id IS NULL AND file_path IS NULL AND status IN ('open', 'snoozed') AND json_extract(options_json, '$.goalID') IS NULL AND COALESCE(json_extract(options_json, '$.managed'), 0) = 0 AND proposed_at IS NULL AND id > ?
                    ORDER BY id LIMIT ?
                    """, arguments: [cursor, batch])
            }
            guard let last = ids.last else { return moved }
            after = last
            for id in ids where !taken.contains(id) {
                guard let routine = try await store.routine(id) else { continue }
                if try await move(routine, store: store, home: home, system: system, now: now) { moved += 1; taken.insert(id) }
            }
        }
    }

    private static func move(_ routine: Routine, store: RoutineStore, home: RickHome, system: TimeZone, now: Date) async throws -> Bool {
        let draft = RoutineDraft(name: routine.name, prompt: routine.prompt, schedule: routine.schedule, zone: routine.zone, missed: routine.missed, check: routine.check, options: routine.options)
        let made = RoutineFile.make(from: draft, id: routine.id)
        guard case .success(let read) = RoutineFile.parse(made.text, fileName: made.fileName), read.id == routine.id, read.draft == draft, PromptHash.of(read.body) == PromptHash.of(routine.prompt) else {
            RickLog.error("Routine \(routine.id) stays a row: its file would not read back the same.")
            return false
        }
        try FileManager.default.createDirectory(at: home.routines, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let slug = RoutineFile.slug(made.name)
        for number in 1...999 {
            let path = "routines/" + (number == 1 ? slug : "\(slug)-\(number)") + ".md"
            guard try RoutineDisk.create(made.text, at: home.root.appendingPathComponent(path)) else { continue }
            let summary = read.summary(zone: system, locale: .current, now: now, needsApproval: false)
            try await store.applyFile(routine.id, CachedRoutineFile(path: path, hash: made.hash, text: made.text, summary: summary, file: read), enabled: nil, now: now, system: system)
            return true
        }
        RickLog.error("Routine \(routine.id) stays a row: there are too many files named \(slug).")
        return false
    }

    /// The ids named by the first lines of the files already in the folder. A file this large is not read past its settings.
    private static func existingIDs(in folder: URL) -> Set<String> {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".md") && !$0.hasPrefix(".") }.sorted().prefix(RoutineFiles.maxFiles)
        var ids = Set<String>()
        for name in names {
            guard let data = RoutineDisk.read(folder.appendingPathComponent(name).path), let text = String(data: data, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n", maxSplits: 40, omittingEmptySubsequences: false).prefix(40) where line.hasPrefix("id:") {
                ids.insert(line.dropFirst(3).trimmingCharacters(in: .whitespaces))
            }
        }
        return ids
    }
}
