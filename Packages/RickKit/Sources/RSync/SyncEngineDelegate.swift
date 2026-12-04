import CloudKit
import Foundation
import GRDB
import RHome
import RStore

private struct Draft: Sendable {
    var saves: [CKRecord] = []
    var deletes: [CKRecord.ID] = []
    var waits: [CKRecord.ID] = []
    var seqs: [CKRecord.ID: Int64] = [:]
    var files: [CKRecord.ID: URL] = [:]
}

/// The engine's callbacks. They run on the engine's queues and hop into the coordinator; none of them calls `fetchChanges` or `sendChanges`, and none touches the main actor.
extension SyncCoordinator: CKSyncEngineDelegate {
    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard syncEngine === engine else { return }
        switch event {
        case .stateUpdate(let update):
            heldState = update.stateSerialization
            // The engine reports a new state after almost every event, and each one encodes the whole pending list. The newest is kept and written at most once per interval; a lost one only repeats work, like a crash.
            if stateTimer == nil {
                stateTimer = Task {
                    guard (try? await Task.sleep(for: self.options.stateInterval)) != nil else { return }
                    await self.writeState()
                }
            }
        case .accountChange(let change):
            await accountChanged(change.changeType)
        case .fetchedDatabaseChanges(let changes):
            await zonesChanged(changes.deletions)
        case .fetchedRecordZoneChanges(let changes):
            // Records that arrive from iCloud are background work. The database queues stay at user-initiated, so this lowers the priority of the decoding around the writes, not of the SQL.
            let modifications = changes.modifications.map(\.record), deletions = changes.deletions.map(\.recordID)
            await Task(priority: .utility) { await self.apply(modifications: modifications, deletions: deletions) }.value
        case .sentDatabaseChanges(let sent):
            await zonesSent(sent)
        case .sentRecordZoneChanges(let sent):
            await recordsSent(sent, engine: syncEngine)
        case .willFetchChanges:
            if ready { publish(.syncing) }
        case .willSendChanges:
            inFlight = [:]
            if ready { publish(.syncing) }
        case .willFetchRecordZoneChanges(let will):
            if let zone = zone(of: will.zoneID), case .expired? = reconciling[zone] { reconciling[zone] = .collecting([]) }
        case .didFetchRecordZoneChanges(let did):
            await zoneFetched(did)
        case .didFetchChanges:
            lastSynced = .now
            if ready { settle() }
        case .didSendChanges:
            lastSynced = .now
            if ready { settle() }
            await pushPending()
        @unknown default:
            break
        }
    }

    /// Writes the newest engine state now. Called when sync stops and by the apps when they go to the background, since the engine state is otherwise written on a timer. One row upsert.
    public func saveState() async {
        stateTimer?.cancel()
        await writeState()
    }

    /// Called by the timer itself, which a cancel of its own task would stop from writing.
    private func writeState() async {
        stateTimer = nil
        guard let state = heldState else { return }
        heldState = nil
        do {
            let data = try JSONEncoder().encode(state)
            try await database.writer.write { try SyncStore.set(SyncStateKey.engine, data, in: $0) }
        } catch {
            RickLog.error("Could not save the iCloud engine state: \(RickLog.kind(error), privacy: .public)")
        }
    }

    /// Encodes the latest local row of each pending record, parents first. Each call is one read transaction and O(P + batch) for P pending changes (at most about a thousand).
    /// A record waits (and stays pending) while its parent is not in iCloud yet or while it is still streaming.
    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard ready, syncEngine === engine else { return nil }
        let scope = context.options.scope
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        let parents = pending.filter { $0.syncKey?.type == .segment }
        let ordered = parents + pending.filter { $0.syncKey?.type != .segment }
        let known = codecs, limit = batchLimit, budget = options.batchBytes, force = forceAsset, scratchDirectory = scratch
        let draft: Draft
        do {
            draft = try await database.reader.read { db -> Draft in
                var draft = Draft()
                var bytes = 0
                for change in ordered {
                    guard draft.saves.count + draft.deletes.count < limit, bytes < budget else { break }
                    guard let key = change.syncKey, let codec = known[key.type] else { continue }
                    let id = key.recordID
                    do {
                        let entry = try SyncOutbox.entry(for: key, in: db)
                        var isDelete = entry?.isDelete == true
                        if case .deleteRecord = change { isDelete = true }
                        if !isDelete {
                            let record = try SyncStore.record(for: key, in: db)
                            switch try codec.encode(key, into: record, in: db) {
                            case .send:
                                draft.files[id] = try SyncAssets.spill(record, type: key.type, force: force.contains(id), in: scratchDirectory)
                                bytes += SyncStore.size(of: record)
                                draft.saves.append(record)
                            case .wait:
                                draft.waits.append(id)
                                continue
                            case .gone:
                                isDelete = true
                            }
                        }
                        if isDelete { draft.deletes.append(id) }
                        draft.seqs[id] = entry?.seq
                    } catch {
                        RickLog.error("Could not encode a record for iCloud: \(RickLog.kind(error), privacy: .public)")
                    }
                }
                return draft
            }
        } catch {
            RickLog.error("Could not read records to send to iCloud: \(RickLog.kind(error), privacy: .public)")
            return nil
        }
        inFlight.merge(draft.seqs) { _, new in new }
        spilled.merge(draft.files) { _, new in new }
        waitingOnParent.formUnion(draft.waits.filter { SyncKey(recordID: $0)?.type == .message })
        // A save whose row is gone (or became a delete) leaves as a delete, and the engine's pending entry follows it.
        let saving = Set(ordered.compactMap { change -> CKRecord.ID? in if case .saveRecord(let id) = change { id } else { nil } })
        let turned = draft.deletes.filter(saving.contains)
        if !turned.isEmpty {
            syncEngine.state.remove(pendingRecordZoneChanges: turned.map { .saveRecord($0) })
            syncEngine.state.add(pendingRecordZoneChanges: turned.map { .deleteRecord($0) })
        }
        guard !draft.saves.isEmpty || !draft.deletes.isEmpty else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: draft.saves, recordIDsToDelete: draft.deletes)
    }

    // MARK: sent

    func recordsSent(_ sent: CKSyncEngine.Event.SentRecordZoneChanges, engine: CKSyncEngine) async {
        let seqs = inFlight
        var finished = sent.deletedRecordIDs
        for record in sent.savedRecords { flushResults[record.recordID] = flushing.contains(record.recordID) ? .saved : nil }
        for id in sent.deletedRecordIDs + sent.savedRecords.map(\.recordID) {
            if let file = spilled.removeValue(forKey: id) { try? FileManager.default.removeItem(at: file) }
            attempts[id] = nil
            forceAsset.remove(id)
            inFlight[id] = nil
        }
        // A delete of something CloudKit no longer has is a delete done.
        for (id, error) in sent.failedRecordDeletes where error.code == .unknownItem { finished.append(id) }
        do {
            try await database.writer.write { [saved = sent.savedRecords, finished] db in
                for record in saved {
                    guard let key = SyncKey(recordID: record.recordID) else { continue }
                    try SyncStore.saveSystemFields(of: record, in: db)
                    if let seq = seqs[record.recordID] { try SyncOutbox.remove(key, seq: seq, in: db) }
                }
                for id in finished {
                    guard let key = SyncKey(recordID: id) else { continue }
                    try SyncStore.removeRecord(key, in: db)
                    if let seq = seqs[id] { try SyncOutbox.remove(key, seq: seq, in: db) }
                }
            }
        } catch {
            RickLog.error("Could not record what iCloud received: \(RickLog.kind(error), privacy: .public)")
        }

        var again: [CKSyncEngine.PendingRecordZoneChange] = []
        if !sent.savedRecords.isEmpty, !quotaBlocked.isEmpty {
            again += quotaBlocked.map { .saveRecord($0) }
            quotaBlocked = []
        }
        // A message waiting for its conversation can go now that a conversation was saved.
        var released: [CKRecord.ID] = []
        if sent.savedRecords.contains(where: { $0.recordType == SyncType.segment.rawValue }), !waitingOnParent.isEmpty {
            released = Array(waitingOnParent)
            again += released.map { .saveRecord($0) }
            waitingOnParent = []
        }
        var halved = false
        for failure in sent.failedRecordSaves {
            let id = failure.record.recordID, error = failure.error
            guard let key = SyncKey(recordID: id) else { continue }
            RickLog.notice("A \(key.type.rawValue, privacy: .public) save came back from iCloud with \(RickLog.kind(error), privacy: .public)")
            switch error.code {
            case .serverRecordChanged:
                if await resolve(failure.record, server: error.serverRecord, key: key, seq: seqs[id]) { again.append(.saveRecord(id)) }
            case .zoneNotFound:
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: id.zoneID))])
                again.append(.saveRecord(id))
            case .unknownItem:
                // CloudKit lost the record this tag belonged to; save it as a new one.
                try? await database.writer.write { try SyncStore.clearSystemFields(of: key, in: $0) }
                again.append(.saveRecord(id))
            case .quotaExceeded:
                quotaBlocked.insert(id)
                publish(.error(String(localized: "iCloud storage is full.")))
            case .limitExceeded:
                if batchLimit > 1 {
                    if !halved { batchLimit = max(1, batchLimit / 2) }
                    halved = true
                    again.append(.saveRecord(id))
                } else if forceAsset.insert(id).inserted {
                    again.append(.saveRecord(id))
                } else {
                    RickLog.error("A \(key.type.rawValue, privacy: .public) record is too large for iCloud and was dropped")
                    publish(.error("record too large"))
                    try? await database.writer.write { if let seq = seqs[id] { try SyncOutbox.remove(key, seq: seq, in: $0) } }
                }
            case .batchRequestFailed:
                // Another record of the atomic batch was refused and this one went down with it. The culprit's own error is logged above and bounds the loop.
                if retry(id, limit: 10) { again.append(.saveRecord(id)) }
                else { RickLog.error("A \(key.type.rawValue, privacy: .public) record kept failing with its batch and was left queued") }
            case .networkUnavailable, .networkFailure:
                publish(.offline)
            case .requestRateLimited, .zoneBusy, .serviceUnavailable:
                note(error)
            case .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled:
                break
            default:
                if retry(id) { again.append(.saveRecord(id)) }
            }
        }
        for (id, error) in sent.failedRecordDeletes {
            RickLog.notice("A delete came back from iCloud with \(RickLog.kind(error), privacy: .public)")
            switch error.code {
            case .unknownItem, .networkUnavailable, .networkFailure, .requestRateLimited, .zoneBusy, .serviceUnavailable, .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled:
                break
            default:
                if retry(id) { again.append(.deleteRecord(id)) }
            }
        }
        if !again.isEmpty { engine.state.add(pendingRecordZoneChanges: again) }
        sendNow(released, via: engine)
    }

    /// A record the engine dropped is queued again, at most three times in a row, so one that CloudKit always refuses cannot make a send loop.
    private func retry(_ id: CKRecord.ID, limit: Int = 3) -> Bool {
        attempts[id, default: 0] += 1
        return attempts[id, default: 0] <= limit
    }

    /// `serverRecordChanged`. A flushed lease or claim must lose to the server copy, so it is reported and not retried. Any other record, flushed or not, is merged by its
    /// codec onto the server copy, the merge is applied to the local row (so fields the server won are not sent back), and the key is queued to go again.
    private func resolve(_ local: CKRecord, server: CKRecord?, key: SyncKey, seq: Int64?) async -> Bool {
        guard let server, let codec = codecs[key.type] else { return false }
        let isFlush = flushing.contains(local.recordID)
        if isFlush {
            flushResults[local.recordID] = .conflict
            RickLog.notice("A \(key.type.rawValue, privacy: .public) save lost to a newer copy in iCloud")
        }
        let serverWins = isFlush && [.lease, .routineRun, .macTask].contains(key.type)
        if !serverWins, !retry(local.recordID) {
            RickLog.error("A \(key.type.rawValue, privacy: .public) record kept conflicting and was left queued")
            return false
        }
        let merged = serverWins ? server : codec.merge(local: local, server: server)
        do {
            try await database.writer.write { db in
                if serverWins {
                    try SyncStore.saveSystemFields(of: server, in: db)
                    if let seq { try SyncOutbox.remove(key, seq: seq, in: db) }
                    // The row the caller reads next must be the winner's, even when this device's fetch token is already past it.
                    try SyncApply.quiet(db) { _ = try codec.apply(server, in: db) }
                    return
                }
                try SyncApply.quiet(db) {
                    try SyncAssets.fill(merged, type: key.type)
                    if case .applied = try codec.apply(merged, in: db) { try SyncStore.saveSystemFields(of: merged, in: db) }
                }
            }
        } catch {
            RickLog.error("Could not merge a conflicting record: \(RickLog.kind(error), privacy: .public)")
            return false
        }
        return !serverWins
    }

    func zonesSent(_ sent: CKSyncEngine.Event.SentDatabaseChanges) async {
        let made = sent.savedZones.compactMap { zone(of: $0.zoneID)?.rawValue }
        let gone = sent.deletedZoneIDs.compactMap { zone(of: $0)?.rawValue }
        for failure in sent.failedZoneSaves { note(failure.error) }
        try? await database.writer.write {
            try SyncStore.addNames(SyncStateKey.zonesReady, made, in: $0)
            try SyncStore.removeNames(SyncStateKey.zonesReady, gone, in: $0)
        }
    }

    // MARK: zones and accounts

    /// A zone that CloudKit removed (the user cleared iCloud data, or it was deleted) is rebuilt from this device, the safe choice: nothing local is destroyed.
    private func zonesChanged(_ deletions: [CKDatabase.DatabaseChange.Deletion]) async {
        for deletion in deletions {
            guard let zone = zone(of: deletion.zoneID), let engine else { continue }
            RickLog.notice("The \(zone.rawValue, privacy: .public) zone was removed from iCloud and will be uploaded again")
            let types = SyncType.allCases.filter { $0.zone == zone }
            let queued = Set(types).intersection(codecs.keys)
            do {
                try await database.writer.write { db in
                    try SyncStore.removeNames(SyncStateKey.zonesReady, [zone.rawValue], in: db)
                    try db.execute(sql: "UPDATE sync_record SET system_fields = NULL WHERE record_type IN (\(databaseQuestionMarks(count: types.count)))", arguments: StatementArguments(types.map(\.rawValue)))
                    try SyncOutbox.backfill(queued, in: db)
                }
            } catch {
                RickLog.error("Could not queue a removed zone for upload: \(RickLog.kind(error), privacy: .public)")
                continue
            }
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zone.id))])
            handedSeq = 0
            await pushPending()
        }
    }

    /// Sign-out keeps local data and sleeps. Sign-in and a switch start a fresh engine: `adopt` compares the account with the one this install syncs with and,
    /// when it differs, forgets what the old account knew and queues the local data for the new one.
    func accountChanged(_ change: CKSyncEngine.Event.AccountChange.ChangeType) async {
        switch change {
        case .signOut:
            await saveState()
            dropEngine()
            publish(.unavailable(.noAccount))
        case .signIn, .switchAccounts:
            // A fresh engine announces the account it was made for; rebuilding on that would make an engine per event, without end.
            if let user = try? await account.userRecordName(), SyncAccountID.hash(user) == engineAccount { return }
            await saveState()
            dropEngine()
            quotaBlocked = []
            await evaluate()
        @unknown default:
            break
        }
    }

    private func zoneFetched(_ did: CKSyncEngine.Event.DidFetchRecordZoneChanges) async {
        guard let zone = zone(of: did.zoneID) else { return }
        if let error = did.error {
            // The engine fetches the zone again from the start; whatever that fetch does not return was deleted while this device was away.
            if error.code == .changeTokenExpired { reconciling[zone] = .expired }
            note(error)
            return
        }
        if case .collecting(let seen)? = reconciling.removeValue(forKey: zone) { await reconcileDeletes(zone, seen: seen) }
        try? await database.writer.write { try SyncStore.addNames(SyncStateKey.firstSyncDone, [zone.rawValue], in: $0) }
    }
}

private extension CKSyncEngine.PendingRecordZoneChange {
    var syncKey: SyncKey? {
        switch self {
        case .saveRecord(let id), .deleteRecord(let id): SyncKey(recordID: id)
        @unknown default: nil
        }
    }
}
