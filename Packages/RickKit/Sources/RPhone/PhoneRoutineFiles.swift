import Foundation
import GRDB
import RChat
import RStore
import RToolsCore

/// How the phone changes a routine file, which only the Mac holds. A change is a proposal written onto the routine's synced row, never onto its definition: the Mac checks it against the file it has,
/// applies it, and says on the row when it has or why it could not. Reading works from the file text and summary the Mac last synced, so it works offline.
public struct PhoneRoutineFiles: RoutineFileEditing {
    private let routines: RoutineStore
    private let database: RickDatabase
    private let now: @Sendable () -> Date
    private let zone: @Sendable () -> TimeZone

    public init(routines: RoutineStore, database: RickDatabase, now: @escaping @Sendable () -> Date = { Date() }, zone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent }) {
        self.routines = routines; self.database = database; self.now = now; self.zone = zone
    }

    /// `RoutineFiles.heartbeatID`, which only the Mac's file watcher defines.
    private static let heartbeatID = "hb_main"

    private struct Held: Sendable { var path: String?, hash: String?, text: String?, summary: String?, editable: Bool }

    private func held(_ id: String) async throws -> Held? {
        try await database.reader.read { db in
            try Row.fetchOne(db, sql: "SELECT file_path, file_hash, file_text, file_summary, (file_path IS NOT NULL OR proposed_at IS NOT NULL) AS editable FROM routines WHERE id = ?", arguments: [id])
                .map { Held(path: $0["file_path"], hash: $0["file_hash"], text: $0["file_text"], summary: $0["file_summary"], editable: $0["editable"]) }
        }
    }

    public func snapshot(_ id: String) async throws -> RoutineFileSnapshot? {
        guard let held = try await held(id) else { return nil }
        let summary = held.summary.flatMap { try? JSONDecoder().decode(RoutineFileSummary.self, from: Data($0.utf8)) }
        return RoutineFileSnapshot(id: id, path: held.path, hash: held.hash, text: held.text, summary: summary)
    }

    public func plan(_ text: String, replacing id: String?) async throws -> RoutineFilePlan {
        var base: Held?
        if let id {
            base = try await held(id)
            guard base?.editable == true else { throw ChatError.invalidRequest("\(id) is not a routine file. Use list to see which routines are files.") }
        }
        let name = base?.path.map { ($0 as NSString).lastPathComponent } ?? "routine.md"
        switch RoutineFile.parse(text, fileName: name, kind: id == Self.heartbeatID ? .heartbeat : .routine) {
        case .failure(let failure): throw failure
        case .success(let file):
            if id == nil {
                do { try RoutineStore.validate(file.draft, now: now()) } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
            }
            return RoutineFilePlan(id: id ?? file.id, file: file, baseHash: base?.hash, diff: ScheduleTool.lineDiff(from: base?.text ?? "", to: file.text), isNew: id == nil, needsApproval: file.hasShell || !file.allow.isEmpty)
        }
    }

    public func write(_ plan: RoutineFilePlan, recordingApproval: Bool) async throws -> RoutineFileOutcome {
        let stamp = now()
        var id = plan.id ?? plan.file.id ?? "", text = plan.file.text
        if plan.isNew {
            do { id = try await routines.add(plan.file.draft, now: stamp, system: zone()).id } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
            text = ScheduleTool.settingID(id, in: text)
        }
        let (target, proposal, base, isNew) = (id, text, plan.baseHash, plan.isNew)
        do {
            // `add` made the row so it lists at once, switched on as Rick-written routines are.
            try await database.writer.mappedWrite { db in
                try db.execute(sql: "UPDATE routines SET proposed_text = ?, proposed_base = ?, proposed_at = ? WHERE id = ?", arguments: [proposal, base, stamp, target])
                guard db.changesCount == 1 else { throw ChatError.invalidRequest("No routine \(target).") }
            }
        } catch {
            if isNew { try? await routines.remove(target) }
            throw error
        }
        return RoutineFileOutcome(id: id, applied: false, path: nil, note: "Saved on this phone. The Mac saves the file when it is next online, and the routine says Waiting for your Mac until then. A new routine is on once the Mac has saved it. If the file changed on the Mac meanwhile, it says so there." + (plan.needsApproval ? " Its shell steps and allowed actions are approved on the Mac before they run." : ""))
    }
}
