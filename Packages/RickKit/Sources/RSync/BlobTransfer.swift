import CloudKit
import Foundation
import GRDB
import ImageIO
import RHome
import RStore
import Synchronization
import UniformTypeIdentifiers

public enum BlobError: Error, Equatable, LocalizedError {
    case notInICloud, iCloudUnavailable, badName

    public var errorDescription: String? {
        switch self {
        case .notInICloud: String(localized: "This file is not in iCloud.")
        case .iCloudUnavailable: String(localized: "iCloud is not available right now.")
        case .badName: String(localized: "This is not an attachment file.")
        }
    }
}

/// Attachment bytes as `AttachmentBlob` records in the private database's default zone, outside the sync engine, so a new device downloads a file only when it is shown.
/// One transfer runs at a time. Nothing here is read into memory: an upload hands CloudKit the file, a download is moved from the file CloudKit wrote. No timer: the owner calls
/// `drain()` after a sync settles and `evictIfNeeded` when the app goes to the background.
public actor BlobTransfer: AttachmentFetching {
    /// The phone keeps `cap` bytes of attachments and, once over it, evicts the least recently used uploaded files down to `floor`. The Mac keeps everything.
    public struct CacheLimit: Sendable, Equatable {
        public let cap: Int64, floor: Int64
        public init(cap: Int64, floor: Int64) { self.cap = cap; self.floor = floor }
        public static let phone = CacheLimit(cap: 500_000_000, floor: 400_000_000)
    }

    static let recordType = "AttachmentBlob"
    static let sizeCap: Int64 = 50_000_000
    static let cellularCap: Int64 = 5_000_000
    private static let deletesKey = "blob_deletes"
    private static let thumbCacheLimit = 64

    private let database: RickDatabase
    private let directory: URL
    private let container: @Sendable () -> CKContainer
    private let account: any SyncAccountProviding
    private let limit: CacheLimit?
    private var lane = Task<Void, Never> {}
    private var draining = false
    private var accountReadyUntil = ContinuousClock.now
    private var lastEviction = Date.distantPast
    private var thumbs: [String: AttachmentThumb] = [:]
    private var thumbOrder: [String] = []

    /// `directory` is the attachments folder. `container` and `account` default as in `SyncCoordinator`, so no `CKContainer` exists until an account is known to be ready.
    public init(database: RickDatabase, directory: URL, limit: CacheLimit? = nil,
                container: @escaping @Sendable () -> CKContainer = { CKContainer(identifier: SyncZone.containerID) }, account: (any SyncAccountProviding)? = nil) {
        self.database = database
        self.directory = directory
        self.limit = limit
        self.container = container
        self.account = account ?? LiveSyncAccount(container: container)
    }

    // MARK: AttachmentFetching

    /// The local file, downloaded first when it is not here. A file over 5 MB waits for Wi-Fi. Cancelling the task cancels the CloudKit operation, and nothing is left half written:
    /// the file appears only by one move at the end, so a failed or cancelled download is simply started again by the next call. O(1) memory, O(bytes) network.
    public func ensure(file: String, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        guard Self.valid(file) else { throw BlobError.badName }
        return try await serialized { try await self.download(file, progress: progress) }
    }

    /// The preview of a file: made from the local file when there is one, else fetched (metadata and the 96 px thumbnail, never the file) and kept in a small cache.
    public func thumbnail(file: String) async -> AttachmentThumb? {
        guard Self.valid(file) else { return nil }
        if let kept = thumbs[file] { return kept }
        let local = directory.appendingPathComponent(file)
        let found: AttachmentThumb?
        if FileManager.default.fileExists(atPath: local.path) {
            found = Self.preview(of: local).map { AttachmentThumb(jpeg: $0.jpeg ?? Data(), width: $0.width, height: $0.height, bytes: Self.size(of: local)) }
        } else {
            found = try? await serialized { try await self.metadata(of: file) }
        }
        if let found, !found.jpeg.isEmpty { keep(found, for: file) }
        return found
    }

    // MARK: upload

    /// Uploads, one at a time, the files a sent message names, then removes the iCloud copies queued by `removeRemote`. A failure stops the pass and leaves the rest queued:
    /// the next call tries again, and a `retryAfter` from iCloud is waited out once. O(P) for P pending files, each an indexed lookup.
    public func drain() async {
        guard !draining else { return }
        draining = true
        defer { draining = false }
        // Two local reads decide whether there is anything to do, so an idle sync never asks iCloud about the account.
        guard (try? await database.reader.read({ try !Self.sentPending(in: $0).isEmpty || !SyncStore.names(Self.deletesKey, in: $0).isEmpty })) == true else { return }
        guard await accountStatus() == nil else { return }
        do {
            try await removeQueuedRemote()
            while !Task.isCancelled {
                let files = try await database.reader.read { try Self.sentPending(in: $0) }
                if files.isEmpty { return }
                for file in files { try await serialized { try await self.upload(file) } }
            }
        } catch is CancellationError {
        } catch {
            RickLog.info("Attachment upload paused: \(RickLog.kind(error), privacy: .public)")
        }
    }

    /// Pending files whose message record CloudKit already has, so a message never points at a blob that will never exist.
    private static func sentPending(in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT b.file FROM sync_blob b WHERE b.state = 'pending' AND EXISTS (
                SELECT 1 FROM attachment_ref r JOIN sync_record s
                    ON s.record_type = 'Message' AND s.record_name = 'msg-' || r.message_id AND s.system_fields IS NOT NULL
                WHERE r.file = b.file) LIMIT 20
            """)
    }

    private func upload(_ file: String) async throws {
        let url = directory.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: url.path) else { return try await mark(file, "remote", bytes: nil) }
        let bytes = Self.size(of: url)
        // A file too large to sync stays on this device only; the row goes so it is not looked at again.
        guard bytes <= Self.sizeCap else { return try await database.writer.write { try $0.execute(sql: "DELETE FROM sync_blob WHERE file = ?", arguments: [file]) } }
        let record = CKRecord(recordType: Self.recordType, recordID: CKRecord.ID(recordName: SyncName.blob(file: file)))
        record.set("file", CKAsset(fileURL: url))
        record.set("bytes", Int(bytes))
        record.set("mediaType", UTType(filenameExtension: url.pathExtension)?.preferredMIMEType)
        if let preview = Self.preview(of: url) {
            record.set("width", preview.width)
            record.set("height", preview.height)
            record.set("thumb", preview.jpeg)
        }
        try await retryingOnce { try await self.save(record, cellular: bytes <= Self.cellularCap) }
        try await mark(file, "uploaded", bytes: bytes, used: true)
    }

    private func save(_ record: CKRecord, cellular: Bool) async throws {
        let operation = CKModifyRecordsOperation(recordsToSave: [record])
        operation.savePolicy = .ifServerRecordUnchanged
        operation.configuration = Self.configuration(cellular: cellular, qos: .utility)
        let failure = Failure()
        // A blob is immutable and named by its content, so a copy another device saved first is the same file.
        operation.perRecordSaveBlock = { _, result in
            if case .failure(let error) = result, (error as? CKError)?.code != .serverRecordChanged { failure.set(error) }
        }
        try await perform(operation, failure: failure) { operation.modifyRecordsResultBlock = $0 }
    }

    // MARK: download

    private func download(_ file: String, progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        let url = directory.appendingPathComponent(file)
        if FileManager.default.fileExists(atPath: url.path) {
            try await touch(file)
            return url
        }
        guard await accountStatus() == nil else { throw BlobError.iCloudUnavailable }
        let known = try await database.reader.read { try Int64.fetchOne($0, sql: "SELECT bytes FROM sync_blob WHERE file = ?", arguments: [file]) } ?? 0
        var bytes = known
        if bytes == 0 { bytes = try await metadata(of: file).bytes }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fetched = try await retryingOnce {
            try await self.fetch(file, keys: ["file"], into: url, cellular: bytes <= Self.cellularCap, qos: .userInitiated, progress: progress)
        }
        guard fetched.moved else { throw BlobError.notInICloud }
        try await mark(file, "uploaded", bytes: bytes, used: true)
        return url
    }

    private func metadata(of file: String) async throws -> AttachmentThumb {
        guard await accountStatus() == nil else { throw BlobError.iCloudUnavailable }
        let found = try await retryingOnce {
            try await self.fetch(file, keys: ["thumb", "width", "height", "bytes"], into: nil, cellular: true, qos: .utility, progress: nil)
        }
        try await mark(file, "remote", bytes: found.bytes)
        return AttachmentThumb(jpeg: found.thumb ?? Data(), width: found.width, height: found.height, bytes: found.bytes)
    }

    private struct Fetched: Sendable {
        var thumb: Data?
        var width = 0, height = 0
        var bytes: Int64 = 0
        var moved = false
    }

    /// Fetches one record. With `destination`, the downloaded asset is moved there from inside the callback, before CloudKit can reclaim its temporary file.
    private func fetch(_ file: String, keys: [String], into destination: URL?, cellular: Bool, qos: QualityOfService, progress: (@Sendable (Double) -> Void)?) async throws -> Fetched {
        let operation = CKFetchRecordsOperation(recordIDs: [CKRecord.ID(recordName: SyncName.blob(file: file))])
        operation.desiredKeys = keys
        operation.configuration = Self.configuration(cellular: cellular, qos: qos)
        operation.perRecordProgressBlock = { _, fraction in progress?(fraction) }
        let found = Found()
        operation.perRecordResultBlock = { _, result in
            switch result {
            case .failure(let error): found.set(.failure(error))
            case .success(let record):
                var fetched = Fetched(thumb: record.data("thumb"), width: record.int("width") ?? 0, height: record.int("height") ?? 0, bytes: Int64(record.int("bytes") ?? 0))
                if let destination, let source = record.asset("file")?.fileURL {
                    do { try? FileManager.default.removeItem(at: destination); try FileManager.default.moveItem(at: source, to: destination); fetched.moved = true }
                    catch { found.set(.failure(error)); return }
                }
                found.set(.success(fetched))
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Fetched, any Error>) in
                operation.fetchRecordsResultBlock = { result in
                    switch (result, found.take()) {
                    case (_, .success(let fetched)?): continuation.resume(returning: fetched)
                    case (_, .failure(let error)?), (.failure(let error), nil): continuation.resume(throwing: Self.cause(of: error))
                    case (.success, nil): continuation.resume(throwing: BlobError.notInICloud)
                    }
                }
                container().privateCloudDatabase.add(operation)
            }
        } onCancel: { operation.cancel() }
    }

    // MARK: cache

    /// Phone only. Over the cap, deletes least recently used files that are in iCloud, never one in `keeping` (open or pinned) and never one still waiting to upload, down to the floor,
    /// and marks them `remote` so `ensure` fetches them again. At most once an hour. O(F) to total the folder, O(E log B) for E evicted files.
    public func evictIfNeeded(keeping: Set<String>, now: Date = .now) async {
        guard let limit, now.timeIntervalSince(lastEviction) >= 3600 else { return }
        lastEviction = now
        let listed = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var total = listed.reduce(Int64(0)) { $0 + Self.size(of: $1) }
        guard total > limit.cap else { return }
        let candidates = (try? await database.reader.read { try String.fetchAll($0, sql: "SELECT file FROM sync_blob WHERE state = 'uploaded' ORDER BY last_used") }) ?? []
        var evicted: [String] = []
        for file in candidates where total > limit.floor && !keeping.contains(file) && Self.valid(file) {
            let url = directory.appendingPathComponent(file), bytes = Self.size(of: url)
            guard (try? FileManager.default.removeItem(at: url)) != nil else { continue }
            total -= bytes
            evicted.append(file)
        }
        guard !evicted.isEmpty else { return }
        let gone = evicted
        try? await database.writer.write { db in
            for file in gone { try db.execute(sql: "UPDATE sync_blob SET state = 'remote' WHERE file = ?", arguments: [file]) }
        }
    }

    /// Queues the iCloud copies of files this device deleted (`AttachmentStore.onRemoved`, Mac only) and removes what it can now; the rest waits for the next `drain()`.
    public func removeRemote(_ files: [String]) async {
        let named = files.filter(Self.valid)
        guard !named.isEmpty else { return }
        try? await database.writer.write { try SyncStore.addNames(Self.deletesKey, named, in: $0) }
        await drain()
    }

    private func removeQueuedRemote() async throws {
        let queued = try await database.reader.read { Array(try SyncStore.names(Self.deletesKey, in: $0)) }
        for start in stride(from: 0, to: queued.count, by: 100) {
            let batch = Array(queued[start ..< min(start + 100, queued.count)])
            try await serialized { try await self.delete(batch) }
            try await database.writer.write { db in
                try SyncStore.removeNames(Self.deletesKey, batch, in: db)
                for file in batch { try db.execute(sql: "DELETE FROM sync_blob WHERE file = ? AND state = 'remote'", arguments: [file]) }
            }
        }
    }

    private func delete(_ files: [String]) async throws {
        let operation = CKModifyRecordsOperation(recordsToSave: nil, recordIDsToDelete: files.map { CKRecord.ID(recordName: SyncName.blob(file: $0)) })
        operation.configuration = Self.configuration(cellular: true, qos: .utility)
        try await perform(operation, failure: Failure()) { operation.modifyRecordsResultBlock = $0 }
    }

    /// Deletes every attachment record this account holds, for "Also delete from iCloud". O(B) records in pages of 100.
    public func eraseRemote() async throws {
        guard await account.status() == nil else { throw BlobError.iCloudUnavailable }
        let query = CKQuery(recordType: Self.recordType, predicate: NSPredicate(value: true))
        var page = try await container().privateCloudDatabase.records(matching: query, desiredKeys: [], resultsLimit: 100)
        while true {
            let files = page.matchResults.map { String($0.0.recordName.dropFirst(SyncName.blob(file: "").count)) }
            if !files.isEmpty { try await serialized { try await self.delete(files) } }
            guard let cursor = page.queryCursor else { break }
            page = try await container().privateCloudDatabase.records(continuingMatchFrom: cursor, desiredKeys: [], resultsLimit: 100)
        }
    }

    // MARK: plumbing

    /// Each transfer waits for the one before it. A cancelled caller cancels only its own turn.
    private func serialized<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let before = lane
        let turn = Task<T, any Error> {
            await before.value
            try Task.checkCancellation()
            return try await work()
        }
        lane = Task { _ = await turn.result }
        return try await withTaskCancellationHandler { try await turn.value } onCancel: { turn.cancel() }
    }

    /// A ready account is remembered for 30 seconds: a drain runs after every sync settles and the answer costs a CloudKit call.
    private func accountStatus() async -> SyncUnavailable? {
        if ContinuousClock.now < accountReadyUntil { return nil }
        let status = await account.status()
        if status == nil { accountReadyUntil = .now + .seconds(30) }
        return status
    }

    /// One more try after the wait iCloud asked for, then the error goes to the caller.
    private func retryingOnce<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() }
        catch let error as CKError {
            guard let wait = error.retryAfterSeconds else { throw error }
            try await Task.sleep(for: .seconds(min(wait, 60)))
            return try await work()
        }
    }

    private func perform(_ operation: CKModifyRecordsOperation, failure: Failure, install: (@escaping @Sendable (Result<Void, any Error>) -> Void) -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                install { result in
                    switch (result, failure.take()) {
                    case (_, let error?), (.failure(let error), nil): continuation.resume(throwing: Self.cause(of: error))
                    case (.success, nil): continuation.resume()
                    }
                }
                container().privateCloudDatabase.add(operation)
            }
        } onCancel: { operation.cancel() }
    }

    /// The error behind a partial failure of a one-record operation.
    private static func cause(of error: any Error) -> any Error {
        guard let error = error as? CKError else { return error }
        let inner = error.code == .partialFailure ? error.partialErrorsByItemID?.values.first : nil
        let cause = (inner as? CKError) ?? error
        return cause.code == .unknownItem ? BlobError.notInICloud : cause
    }

    private static func configuration(cellular: Bool, qos: QualityOfService) -> CKOperation.Configuration {
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = qos
        configuration.allowsCellularAccess = cellular
        configuration.isLongLived = false
        return configuration
    }

    private final class Failure: Sendable {
        private let error = Mutex<(any Error)?>(nil)
        func set(_ new: any Error) { error.withLock { $0 = $0 ?? new } }
        func take() -> (any Error)? { error.withLock { $0 } }
    }

    private final class Found: Sendable {
        private let result = Mutex<Result<Fetched, any Error>?>(nil)
        func set(_ new: Result<Fetched, any Error>) { result.withLock { $0 = new } }
        func take() -> Result<Fetched, any Error>? { result.withLock { $0 } }
    }

    /// Writes the state of one file. `used` stamps it as just used, which puts it last in line for eviction.
    private func mark(_ file: String, _ state: String, bytes: Int64?, used: Bool = false) async throws {
        let stamp = used ? Date.now.timeIntervalSince1970 : 0
        try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO sync_blob (file, state, bytes, last_used) VALUES (:file, :state, COALESCE(:bytes, 0), :used)
                ON CONFLICT (file) DO UPDATE SET
                    state = CASE WHEN sync_blob.state = 'uploaded' AND :state = 'remote' THEN 'uploaded' ELSE :state END,
                    bytes = COALESCE(:bytes, sync_blob.bytes), last_used = MAX(sync_blob.last_used, :used)
                """, arguments: ["file": file, "state": state, "bytes": bytes, "used": stamp])
        }
    }

    private func touch(_ file: String) async throws {
        try await database.writer.write {
            try $0.execute(sql: "UPDATE sync_blob SET last_used = ?, state = CASE state WHEN 'remote' THEN 'uploaded' ELSE state END WHERE file = ?", arguments: [Date.now.timeIntervalSince1970, file])
        }
    }

    private func keep(_ thumb: AttachmentThumb, for file: String) {
        if thumbs.updateValue(thumb, forKey: file) == nil { thumbOrder.append(file) }
        if thumbOrder.count > Self.thumbCacheLimit { thumbs[thumbOrder.removeFirst()] = nil }
    }

    private static func valid(_ file: String) -> Bool { !file.isEmpty && !file.hasPrefix(".") && !file.contains("/") }

    private static func size(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    /// The pixel size of an image and a 96 px JPEG of at most 16 KB (quality 0.6, then 0.45 and 0.3, else none). ImageIO decodes only the thumbnail. Nil for a file that is not an image.
    private static func preview(of url: URL) -> (jpeg: Data?, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: false, kCGImageSourceThumbnailMaxPixelSize: 96]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return (nil, width, height) }
        for quality in [0.6, 0.45, 0.3] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { break }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(destination), data.length <= 16_384 { return (data as Data, width, height) }
        }
        return (nil, width, height)
    }
}
