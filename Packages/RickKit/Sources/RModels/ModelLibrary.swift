import CryptoKit
import Foundation
import Observation
import RHome

public struct RemoteFile: Sendable, Equatable {
    public var path: String
    public var size: Int64
    /// Hex SHA-256 of the content, when the host publishes one (Hugging Face does for large files).
    public var sha256: String?
    public init(path: String, size: Int64, sha256: String? = nil) { self.path = path; self.size = size; self.sha256 = sha256 }
}

/// Where model bytes come from. The real one talks to Hugging Face; tests script it.
public protocol ModelTransport: Sendable {
    func listFiles(repo: String) async throws -> [RemoteFile]
    /// Appends the bytes of `file` from `offset` to `destination`, reporting the count written so far by this call.
    func fetch(repo: String, file: RemoteFile, offset: Int64, into destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws
}

public enum ModelError: LocalizedError, Equatable {
    case notDownloaded(String)
    case insufficientDisk(model: String, needed: Int64, free: Int64)
    case incomplete(String)
    case busy(String)
    case unsafePath(String)
    case corrupt(String)
    case inUse(String)
    public var errorDescription: String? {
        switch self {
        case .notDownloaded(let name): "\(name) isn’t downloaded."
        case .insufficientDisk(let model, let needed, let free):
            "\(model) needs about \(Self.size(needed)) of free disk space, but this Mac has \(Self.size(free)). Free up space and try again."
        case .incomplete(let file): "The download of \(file) ended early. Try again to resume."
        case .busy(let name): "\(name) is already downloading. Wait for it to finish or cancel it first."
        case .unsafePath(let file): "The model lists a file outside its folder (\(file)), so Rick stopped the download."
        case .inUse(let name): "\(name) is answering right now. Delete it when the reply ends."
        case .corrupt(let file): "\(file) didn’t match its checksum. Try again to download it fresh."
        }
    }
    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
}

/// Layout under `~/.rick/models`: `<org>--<name>` once complete, `<org>--<name>.partial` while downloading.
public struct ModelFolders: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }
    public func directory(for spec: ModelSpec) -> URL? { spec.folderName.map { root.appendingPathComponent($0, isDirectory: true) } }
    func staging(for spec: ModelSpec) -> URL? { spec.folderName.map { root.appendingPathComponent($0 + ".partial", isDirectory: true) } }
    public func isDownloaded(_ spec: ModelSpec) -> Bool {
        guard let directory = directory(for: spec) else { return true }
        guard ModelLibrary.size(of: directory.appendingPathComponent("config.json")) > 0 else { return false }
        let index = directory.appendingPathComponent("model.safetensors.index.json")
        if FileManager.default.fileExists(atPath: index.path) {
            struct WeightIndex: Decodable { let weight_map: [String: String] }
            guard let data = try? Data(contentsOf: index), let manifest = try? JSONDecoder().decode(WeightIndex.self, from: data),
                  !manifest.weight_map.isEmpty else { return false }
            return Set(manifest.weight_map.values).allSatisfy {
                ModelLibrary.isContained($0) && ModelLibrary.size(of: directory.appendingPathComponent($0)) > 0
            }
        }
        return ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).contains {
            $0.hasSuffix(".safetensors") && ModelLibrary.size(of: directory.appendingPathComponent($0)) > 0
        }
    }
}

/// Downloads, resumes, cancels and deletes models. Nothing starts without a call to `download`.
@MainActor @Observable
public final class ModelLibrary {
    /// Space to leave free after a download finishes.
    static let diskReserve: Int64 = 1_000_000_000

    public let folders: ModelFolders
    /// Fraction done for each running download, by model id.
    public private(set) var progress: [String: Double] = [:]
    public private(set) var failures: [String: String] = [:]
    public private(set) var ready: Set<String> = []
    @ObservationIgnored public var onChange: (() -> Void)?
    @ObservationIgnored private let transport: any ModelTransport
    @ObservationIgnored private let freeBytes: @Sendable (URL) -> Int64?
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

    public init(folders: ModelFolders, transport: any ModelTransport = HuggingFaceTransport(), freeBytes: @escaping @Sendable (URL) -> Int64? = ModelLibrary.volumeFreeBytes) {
        self.folders = folders; self.transport = transport; self.freeBytes = freeBytes
        refresh()
    }

    public func refresh() {
        ready = Set(ModelCatalog.all.filter { $0.isDownloadable && folders.isDownloaded($0) }.map(\.id))
    }

    public func isDownloading(_ spec: ModelSpec) -> Bool { tasks[spec.id] != nil }
    public var isBusy: Bool { !tasks.isEmpty }

    /// Bytes already on disk from an earlier, interrupted download.
    public func partialBytes(_ spec: ModelSpec) -> Int64 {
        guard let staging = folders.staging(for: spec),
              let files = FileManager.default.enumerator(at: staging, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } }.reduce(0) { $0 + Int64($1) }
    }

    public func download(_ spec: ModelSpec) {
        guard spec.isDownloadable, tasks[spec.id] == nil else { return }
        if let other = tasks.keys.first.flatMap(ModelCatalog.spec(id:)) {
            failures[spec.id] = ModelError.busy(other.displayName).localizedDescription
            return
        }
        failures[spec.id] = nil
        progress[spec.id] = Double(partialBytes(spec)) / Double(max(spec.diskBytes, 1))
        tasks[spec.id] = Task { [weak self] in
            guard let self else { return }
            do { try await run(spec) }
            catch is CancellationError {}
            catch {
                failures[spec.id] = error.localizedDescription
                RickLog.error("Download of \(spec.displayName) failed: \(error.localizedDescription)")
            }
            progress[spec.id] = nil
            tasks[spec.id] = nil
            refresh()
            onChange?()
        }
        onChange?()
    }

    /// Stops the transfer and keeps the partial files, so the next download resumes.
    public func cancel(_ spec: ModelSpec) { tasks[spec.id]?.cancel() }

    public func delete(_ spec: ModelSpec) async throws {
        let running = tasks[spec.id]
        running?.cancel()
        await running?.value
        for url in [folders.directory(for: spec), folders.staging(for: spec)].compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        failures[spec.id] = nil
        refresh()
        onChange?()
    }

    private func run(_ spec: ModelSpec) async throws {
        guard let repo = spec.huggingFaceID, let staging = folders.staging(for: spec), let final = folders.directory(for: spec) else { return }
        let files = try await transport.listFiles(repo: repo)
        if let unsafe = files.first(where: { !Self.isContained($0.path) }) { throw ModelError.unsafePath(unsafe.path) }
        guard files.contains(where: { $0.path == "config.json" }),
              files.contains(where: { $0.path.hasSuffix(".safetensors") }),
              Set(files.map(\.path)).count == files.count,
              files.allSatisfy({ $0.size > 0 }) else { throw ModelError.incomplete("model file list") }
        var sum: Int64 = 0
        for file in files {
            let (next, overflow) = sum.addingReportingOverflow(file.size)
            guard !overflow, next <= Int64.max - Self.diskReserve else { throw ModelError.incomplete("model file sizes") }
            sum = next
        }
        let total = sum
        let needed = total - partialBytes(spec) + Self.diskReserve
        try FileManager.default.createDirectory(at: folders.root, withIntermediateDirectories: true)
        if let free = freeBytes(folders.root), free < needed {
            throw ModelError.insufficientDisk(model: spec.displayName, needed: needed, free: free)
        }
        // Newest-only buffering: a fast transfer must not queue a UI update per chunk.
        let (updates, report) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = spec.id
        let ui = Task { for await fraction in updates { if Task.isCancelled { break }; progress[id] = fraction } }
        defer { report.finish(); ui.cancel() }

        var finished: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let target = staging.appendingPathComponent(file.path)
            let part = target.appendingPathExtension("part")
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if Self.size(of: target) == file.size {
                // A previous transfer may have completed before cancellation. Size alone
                // cannot distinguish those bytes from a corrupt or replaced weight file.
                if let expected = file.sha256, try await Self.sha256(of: target) != expected {
                    try FileManager.default.removeItem(at: target)
                } else { finished += file.size; continue }
            }
            var resumed = Self.size(of: part)
            if resumed > file.size { try? FileManager.default.removeItem(at: part); resumed = 0 }
            let (offset, base) = (resumed, finished)
            if offset < file.size {
                try await transport.fetch(repo: repo, file: file, offset: offset, into: part) { written in
                    report.yield(min(1, Double(base + offset + written) / Double(total)))
                }
            }
            guard Self.size(of: part) == file.size else { throw ModelError.incomplete(file.path) }
            if let expected = file.sha256, try await Self.sha256(of: part) != expected {
                try? FileManager.default.removeItem(at: part)
                throw ModelError.corrupt(file.path)
            }
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: part, to: target)
            finished += file.size
        }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: final.path) { try FileManager.default.removeItem(at: final) }
        try FileManager.default.moveItem(at: staging, to: final)
    }

    /// A relative path that stays under its folder: no empty, `.` or `..` parts and no backslashes.
    nonisolated static func isContained(_ path: String) -> Bool {
        !path.contains("\\") && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
    }

    /// Streams the file in 4 MiB chunks, so a multi-gigabyte weight file is never held in memory.
    @concurrent nonisolated static func sha256(of url: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) { try Task.checkCancellation() }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    nonisolated public static func volumeFreeBytes(_ url: URL) -> Int64? {
        try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }
}
