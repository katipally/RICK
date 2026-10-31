import CryptoKit
import Foundation
import Testing
@testable import RModels

private final class FakeTransport: ModelTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _offsets: [String: Int64] = [:]
    private var _fetches = 0
    let files: [RemoteFile]
    /// Bytes of the first file to write before hanging, to model a transfer in flight.
    var stallAfter: Int64?

    init(files: [RemoteFile], stallAfter: Int64? = nil) { self.files = files; self.stallAfter = stallAfter }
    var offsets: [String: Int64] { lock.withLock { _offsets } }
    var fetches: Int { lock.withLock { _fetches } }

    func listFiles(repo: String) async throws -> [RemoteFile] { files }

    func fetch(repo: String, file: RemoteFile, offset: Int64, into destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        lock.withLock { _fetches += 1; _offsets[file.path] = offset }
        if !FileManager.default.fileExists(atPath: destination.path) { FileManager.default.createFile(atPath: destination.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var written: Int64 = 0
        let limit = stallAfter.map { min($0, file.size - offset) } ?? file.size - offset
        while written < limit {
            try Task.checkCancellation()
            let step = min(100, limit - written)
            try handle.write(contentsOf: Data(repeating: 7, count: Int(step)))
            written += step
            progress(written)
        }
        if stallAfter != nil && written < file.size - offset { try await Task.sleep(for: .seconds(60)) }
    }
}

private let files = [RemoteFile(path: "config.json", size: 40), RemoteFile(path: "model.safetensors", size: 1_000)]
private let plenty: @Sendable (URL) -> Int64? = { _ in 100_000_000_000 }

@MainActor private func makeLibrary(_ transport: FakeTransport, free: @escaping @Sendable (URL) -> Int64? = plenty) -> (ModelLibrary, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-models-\(UUID().uuidString)", isDirectory: true)
    return (ModelLibrary(folders: ModelFolders(root: root), transport: transport, freeBytes: free), root)
}

@MainActor private func settle(_ library: ModelLibrary, _ spec: ModelSpec) async throws {
    for _ in 0..<2_000 where library.isDownloading(spec) { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!library.isDownloading(spec))
}

@Test @MainActor func downloadPublishesACompleteModelFolder() async throws {
    let transport = FakeTransport(files: files)
    let (library, root) = makeLibrary(transport)
    defer { try? FileManager.default.removeItem(at: root) }
    let spec = ModelCatalog.standard
    #expect(!library.ready.contains(spec.id))
    library.download(spec)
    try await settle(library, spec)
    let folder = try #require(library.folders.directory(for: spec))
    #expect(library.ready.contains(spec.id))
    #expect(library.failures.isEmpty && library.progress.isEmpty)
    #expect(ModelLibrary.size(of: folder.appendingPathComponent("model.safetensors")) == 1_000)
    #expect(!FileManager.default.fileExists(atPath: try #require(library.folders.staging(for: spec)).path))
    #expect(!library.folders.isDownloaded(ModelCatalog.gemmaE4B))
}

@Test @MainActor func cancelKeepsPartialFilesAndResumeContinuesThem() async throws {
    let stalled = FakeTransport(files: files, stallAfter: 500)
    let (library, root) = makeLibrary(stalled)
    defer { try? FileManager.default.removeItem(at: root) }
    let spec = ModelCatalog.standard
    library.download(spec)
    var fraction = 0.0
    for _ in 0..<2_000 where fraction < 0.4 {
        try await Task.sleep(for: .milliseconds(5))
        fraction = library.progress[spec.id] ?? 0
    }
    #expect(fraction >= 0.4 && fraction < 1)
    library.cancel(spec)
    try await settle(library, spec)
    #expect(!library.ready.contains(spec.id))
    #expect(library.failures.isEmpty)
    let partial = library.partialBytes(spec)
    #expect(partial == 540)

    let resumed = FakeTransport(files: files)
    let second = ModelLibrary(folders: library.folders, transport: resumed, freeBytes: plenty)
    second.download(spec)
    try await settle(second, spec)
    #expect(second.ready.contains(spec.id))
    #expect(resumed.offsets["model.safetensors"] == 500)
    #expect(resumed.offsets["config.json"] == nil)
    #expect(ModelLibrary.size(of: try #require(second.folders.directory(for: spec)).appendingPathComponent("model.safetensors")) == 1_000)
}

@Test @MainActor func tooLittleDiskFailsBeforeAnyBytesAreFetched() async throws {
    let transport = FakeTransport(files: files)
    let (library, root) = makeLibrary(transport, free: { _ in 500 })
    defer { try? FileManager.default.removeItem(at: root) }
    let spec = ModelCatalog.standard
    library.download(spec)
    try await settle(library, spec)
    let message = try #require(library.failures[spec.id])
    #expect(message.contains("needs about") && message.contains("free disk space"))
    #expect(transport.fetches == 0)
    #expect(!library.ready.contains(spec.id))
}

@Test @MainActor func onlyOneDownloadRunsAtATime() async throws {
    let transport = FakeTransport(files: files, stallAfter: 100)
    let (library, root) = makeLibrary(transport)
    defer { try? FileManager.default.removeItem(at: root) }
    library.download(ModelCatalog.standard)
    library.download(ModelCatalog.gemmaE4B)
    #expect(library.failures[ModelCatalog.gemmaE4B.id]?.contains("already downloading") == true)
    #expect(!library.isDownloading(ModelCatalog.gemmaE4B))
    library.cancel(ModelCatalog.standard)
    try await settle(library, ModelCatalog.standard)
}

@Test @MainActor func deleteRemovesTheModelAndItsPartialFiles() async throws {
    let (library, root) = makeLibrary(FakeTransport(files: files))
    defer { try? FileManager.default.removeItem(at: root) }
    let spec = ModelCatalog.standard
    library.download(spec)
    try await settle(library, spec)
    #expect(library.ready.contains(spec.id))
    try await library.delete(spec)
    #expect(!library.ready.contains(spec.id))
    #expect(!FileManager.default.fileExists(atPath: try #require(library.folders.directory(for: spec)).path))
}

@Test @MainActor func appleModelCannotBeDownloaded() async {
    let transport = FakeTransport(files: files)
    let (library, root) = makeLibrary(transport)
    defer { try? FileManager.default.removeItem(at: root) }
    library.download(ModelCatalog.apple)
    #expect(!library.isBusy && transport.fetches == 0)
}

@Test @MainActor func fileNamesThatEscapeTheModelFolderAreRejected() async throws {
    for name in ["../escape.json", "/etc/passwd.json", "a/../../b.json", "a//b.json", "./c.json", "a\\b.json"] {
        let (library, root) = makeLibrary(FakeTransport(files: [RemoteFile(path: name, size: 10)]))
        defer { try? FileManager.default.removeItem(at: root) }
        library.download(ModelCatalog.standard)
        try await settle(library, ModelCatalog.standard)
        #expect(library.failures[ModelCatalog.standard.id]?.contains("outside its folder") == true, "\(name)")
        #expect(!library.ready.contains(ModelCatalog.standard.id))
        #expect(!FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appendingPathComponent("escape.json").path))
    }
    #expect(ModelLibrary.isContained("onnx/model.safetensors") && ModelLibrary.isContained("config.json"))
}

private func digest(_ bytes: Int) -> String {
    SHA256.hash(data: Data(repeating: 7, count: bytes)).map { String(format: "%02x", $0) }.joined()
}

@Test @MainActor func checksumMismatchDeletesThePartAndMatchPublishes() async throws {
    let bad = [RemoteFile(path: "config.json", size: 40), RemoteFile(path: "model.safetensors", size: 1_000, sha256: String(repeating: "0", count: 64))]
    let (library, root) = makeLibrary(FakeTransport(files: bad))
    defer { try? FileManager.default.removeItem(at: root) }
    let spec = ModelCatalog.standard
    library.download(spec)
    try await settle(library, spec)
    #expect(library.failures[spec.id]?.contains("checksum") == true)
    #expect(!library.ready.contains(spec.id))
    let staging = try #require(library.folders.staging(for: spec))
    #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("model.safetensors.part").path))

    let good = [RemoteFile(path: "config.json", size: 40), RemoteFile(path: "model.safetensors", size: 1_000, sha256: digest(1_000))]
    let second = ModelLibrary(folders: library.folders, transport: FakeTransport(files: good), freeBytes: plenty)
    second.download(spec)
    try await settle(second, spec)
    #expect(second.ready.contains(spec.id) && second.failures.isEmpty)
}

@Test func sha256StreamsAcrossChunkBoundaries() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("sha-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: url) }
    let size = (4 << 20) * 2 + 123
    try Data(repeating: 7, count: size).write(to: url)
    #expect(try await ModelLibrary.sha256(of: url) == digest(size))
}

@Test @MainActor func resumeRechecksCompletedWeightsAndRepairsCorruption() async throws {
    let checked = [files[0], RemoteFile(path: "model.safetensors", size: 1_000, sha256: digest(1_000))]
    let transport = FakeTransport(files: checked)
    let (library, root) = makeLibrary(transport)
    defer { try? FileManager.default.removeItem(at: root) }
    let spec = ModelCatalog.standard
    let staging = try #require(library.folders.staging(for: spec))
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    try Data(repeating: 0, count: 1_000).write(to: staging.appendingPathComponent("model.safetensors"))
    library.download(spec)
    try await settle(library, spec)
    #expect(library.failures.isEmpty && library.ready.contains(spec.id))
    #expect(transport.offsets["model.safetensors"] == 0)
    let final = try #require(library.folders.directory(for: spec))
    #expect(try await ModelLibrary.sha256(of: final.appendingPathComponent("model.safetensors")) == digest(1_000))
}

@Test @MainActor func completePartIsVerifiedWithoutAnOutOfRangeRequest() async throws {
    let checked = [files[0], RemoteFile(path: "model.safetensors", size: 1_000, sha256: digest(1_000))]
    let transport = FakeTransport(files: checked)
    let (library, root) = makeLibrary(transport)
    defer { try? FileManager.default.removeItem(at: root) }
    let spec = ModelCatalog.standard
    let staging = try #require(library.folders.staging(for: spec))
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    try Data(repeating: 7, count: 1_000).write(to: staging.appendingPathComponent("model.safetensors.part"))
    library.download(spec)
    try await settle(library, spec)
    #expect(library.failures.isEmpty && library.ready.contains(spec.id))
    #expect(transport.offsets["model.safetensors"] == nil)
}

@Test @MainActor func incompleteOrAmbiguousManifestsNeverPublish() async throws {
    for listing in [[], [files[0]], [files[1]], files + [files[0]], [files[0], RemoteFile(path: "model.safetensors", size: -1)]] {
        let transport = FakeTransport(files: listing)
        let (library, root) = makeLibrary(transport)
        defer { try? FileManager.default.removeItem(at: root) }
        library.download(ModelCatalog.standard)
        try await settle(library, ModelCatalog.standard)
        #expect(transport.fetches == 0 && !library.ready.contains(ModelCatalog.standard.id))
        #expect(library.failures[ModelCatalog.standard.id] != nil)
    }
}

@Test func resumeRejectsMismatchedServerRanges() throws {
    let url = URL(string: "https://huggingface.co/model")!
    let good = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 500-999/1000"])!
    try HuggingFaceTransport.validateRange(good, offset: 500, localSize: 500)
    #expect(throws: URLError.self) { try HuggingFaceTransport.validateRange(good, offset: 400, localSize: 400) }
    #expect(throws: URLError.self) { try HuggingFaceTransport.validateRange(good, offset: 500, localSize: 300) }
    let missing = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [:])!
    #expect(throws: URLError.self) { try HuggingFaceTransport.validateRange(missing, offset: 500, localSize: 500) }
}

@Test func configAloneAndMissingWeightShardsAreNotReady() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-readiness-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let folders = ModelFolders(root: root)
    let folder = try #require(folders.directory(for: ModelCatalog.standard))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: folder.appendingPathComponent("config.json"))
    #expect(!folders.isDownloaded(ModelCatalog.standard))
    try Data([7]).write(to: folder.appendingPathComponent("model.safetensors"))
    #expect(folders.isDownloaded(ModelCatalog.standard))
    try Data(#"{"weight_map":{"a":"model.safetensors","b":"missing.safetensors"}}"#.utf8)
        .write(to: folder.appendingPathComponent("model.safetensors.index.json"))
    #expect(!folders.isDownloaded(ModelCatalog.standard))
}
