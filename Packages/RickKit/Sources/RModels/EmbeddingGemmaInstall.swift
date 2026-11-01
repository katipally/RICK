import CryptoKit
import Foundation

/// Fetches only the text tower of EmbeddingGemma 2 (about 150 MB of the 1.1 GB mlx-community repo, which also holds the image and audio encoders) with HTTP range requests.
/// Every file is pinned to one revision and checked by size and SHA-256, and a stopped download resumes where it ended.
enum EmbeddingGemmaInstall {
    static let repository = "mlx-community/embeddinggemma-2-4bit"
    static let revision = "8ab839e127cb8cb305edd71fb7a02c82f2d49ab3"
    static let files: [(name: String, bytes: Int64, sha256: String)] = [
        ("config.json", 5463, "1de4f0de47333d33fc3aa06811193e47908e269021a428a6076ecc23df704ed7"),
        ("tokenizer_config.json", 1599, "17bd5d6e9364ca49a534e1502076593317c298d4a663623091ed45388f004874"),
        ("tokenizer.json", 32_170_510, "4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4")
    ]
    /// The language model tensors packed back to back, as the weights file holds them.
    static let weightBytes: Int64 = 152_549_424
    static let weightSHA256 = "d47ba18f15869c4a4c3246e742a3d1c45c43f66f5ba6f8fd83825e3bd483c052"
    static let weightsName = "model.safetensors"
    /// Neighbouring tensors closer than this are read in one request: 147 requests instead of 343 for the same bytes.
    static let mergeGap: Int64 = 65_536
    static let step: Int64 = 8 << 20

    static func isInstalled(_ directory: URL) -> Bool {
        (files.map(\.name) + [weightsName]).allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    static func install(into directory: URL, session: URLSession = URLSession(configuration: .ephemeral)) async throws {
        guard !isInstalled(directory) else { return }
        let staging = directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + ".partial", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for file in files where !FileManager.default.fileExists(atPath: staging.appendingPathComponent(file.name).path) {
            try await download(file, into: staging, session)
        }
        try await downloadWeights(into: staging, session)
        try FileManager.default.moveItem(at: staging, to: directory)
    }

    private static func fetch(_ name: String, _ range: Range<Int64>, _ session: URLSession) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(name)")!, timeoutInterval: 60)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 206, Int64(data.count) == range.count else { throw URLError(.badServerResponse) }
        return data
    }

    private static func download(_ file: (name: String, bytes: Int64, sha256: String), into staging: URL, _ session: URLSession) async throws {
        let part = staging.appendingPathComponent(file.name + ".part")
        if !FileManager.default.fileExists(atPath: part.path) { FileManager.default.createFile(atPath: part.path, contents: nil) }
        let handle = try FileHandle(forUpdating: part)
        defer { try? handle.close() }
        var done = min(Int64(try handle.seekToEnd()), file.bytes)
        try handle.truncate(atOffset: UInt64(done))
        while done < file.bytes {
            try Task.checkCancellation()
            let end = min(done + step, file.bytes)
            try handle.write(contentsOf: try await fetch(file.name, done..<end, session))
            done = end
        }
        guard try sha256(of: part, from: 0) == file.sha256 else {
            try? FileManager.default.removeItem(at: part)
            throw URLError(.cannotParseResponse)
        }
        try FileManager.default.moveItem(at: part, to: staging.appendingPathComponent(file.name))
    }

    private struct Tensor { let name: String, dtype: String, shape: [Int], source: Range<Int64> }

    private static func downloadWeights(into staging: URL, _ session: URLSession) async throws {
        let final = staging.appendingPathComponent(weightsName)
        guard !FileManager.default.fileExists(atPath: final.path) else { return }
        let prefix = try await fetch(weightsName, 0..<8, session)
        let headerLength = Int64(prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        let base = 8 + headerLength
        guard headerLength < 1 << 24, let table = try JSONSerialization.jsonObject(with: try await fetch(weightsName, 8..<base, session)) as? [String: [String: Any]] else { throw URLError(.cannotParseResponse) }
        let tensors = table.compactMap { name, entry -> Tensor? in
            guard name.hasPrefix("language_model."), let dtype = entry["dtype"] as? String, let shape = entry["shape"] as? [Int], let o = entry["data_offsets"] as? [Int64], o.count == 2 else { return nil }
            return Tensor(name: name, dtype: dtype, shape: shape, source: o[0]..<o[1])
        }.sorted { $0.source.lowerBound < $1.source.lowerBound }
        var groups: [[Tensor]] = []
        for tensor in tensors {
            if let last = groups.last?.last, tensor.source.lowerBound - last.source.upperBound <= mergeGap { groups[groups.count - 1].append(tensor) } else { groups.append([tensor]) }
        }
        var packed: [String: Any] = ["__metadata__": ["format": "mlx"]]
        var size: Int64 = 0
        for tensor in tensors {
            packed[tensor.name] = ["dtype": tensor.dtype, "shape": tensor.shape, "data_offsets": [size, size + Int64(tensor.source.count)]]
            size += Int64(tensor.source.count)
        }
        guard size == weightBytes else { throw URLError(.cannotParseResponse) }
        var header = try JSONSerialization.data(withJSONObject: packed, options: [.sortedKeys, .withoutEscapingSlashes])
        header.append(Data(repeating: 0x20, count: (8 - header.count % 8) % 8))
        let prefixed = withUnsafeBytes(of: UInt64(header.count).littleEndian) { Data($0) } + header
        let start = Int64(prefixed.count)

        let part = staging.appendingPathComponent(weightsName + ".part")
        if !FileManager.default.fileExists(atPath: part.path) { FileManager.default.createFile(atPath: part.path, contents: nil) }
        let handle = try FileHandle(forUpdating: part)
        defer { try? handle.close() }
        // Resume at the last whole group; a header that is not ours (or a short file) starts over.
        let onDisk = Int64(try handle.seekToEnd())
        var kept = start, skip = 0
        var head = Data()
        if onDisk >= start { try handle.seek(toOffset: 0); head = try handle.read(upToCount: Int(start)) ?? Data() }
        if head == prefixed {
            for group in groups {
                let next = kept + group.reduce(0) { $0 + Int64($1.source.count) }
                guard next <= onDisk else { break }
                kept = next; skip += 1
            }
        } else { kept = start }
        try handle.truncate(atOffset: UInt64(kept))
        try handle.seek(toOffset: 0)
        if kept == start { try handle.write(contentsOf: prefixed) }
        try handle.seekToEnd()
        for group in groups.dropFirst(skip) {
            try Task.checkCancellation()
            let origin = group[0].source.lowerBound
            let data = try await fetch(weightsName, (base + origin)..<(base + group[group.count - 1].source.upperBound), session)
            for tensor in group { try handle.write(contentsOf: data[Int(tensor.source.lowerBound - origin)..<Int(tensor.source.upperBound - origin)]) }
        }
        guard try sha256(of: part, from: start) == weightSHA256 else {
            try? FileManager.default.removeItem(at: part)
            throw URLError(.cannotParseResponse)
        }
        try FileManager.default.moveItem(at: part, to: final)
    }

    private static func sha256(of url: URL, from offset: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
