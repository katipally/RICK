import Foundation

/// Downloads a model repository from huggingface.co with plain HTTP range requests, so an interrupted file resumes where it stopped.
public struct HuggingFaceTransport: ModelTransport {
    public init() {}

    public func listFiles(repo: String) async throws -> [RemoteFile] {
        guard let url = URL(string: "https://huggingface.co/api/models/\(repo)/tree/main?recursive=true") else { throw URLError(.badURL) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        try Self.check(response)
        struct Entry: Decodable {
            struct LFS: Decodable { let size: Int64, oid: String }
            let type: String, path: String
            let size: Int64?
            let lfs: LFS?
        }
        // The same patterns mlx-swift-lm downloads: weights, configs, tokenizer and chat template.
        return try JSONDecoder().decode([Entry].self, from: data).compactMap { entry in
            guard entry.type == "file", [".safetensors", ".json", ".jinja"].contains(where: entry.path.hasSuffix) else { return nil }
            return RemoteFile(path: entry.path, size: entry.lfs?.size ?? entry.size ?? 0, sha256: entry.lfs?.oid)
        }
    }

    public func fetch(repo: String, file: RemoteFile, offset: Int64, into destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let path = file.path.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        guard let url = URL(string: "https://huggingface.co/\(repo)/resolve/main/\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let writer = ChunkWriter(destination: destination, resumeOffset: offset, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: writer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                writer.start(task, continuation)
            }
        } onCancel: { task.cancel() }
    }

    /// Validate the resume position before appending any server bytes.
    static func validateRange(_ response: HTTPURLResponse, offset: Int64, localSize: Int64) throws {
        guard response.statusCode == 206 else { return }
        guard localSize == offset,
              let range = response.value(forHTTPHeaderField: "Content-Range"),
              range.hasPrefix("bytes \(offset)-") else {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "Hugging Face returned a mismatched download range. Retry the download."])
        }
    }

    static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "Hugging Face answered with status \((response as? HTTPURLResponse)?.statusCode ?? 0)."])
        }
    }
}

/// Appends each received chunk to the destination file. The session's delegate queue is serial, so no locking is needed.
private final class ChunkWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destination: URL
    private let resumeOffset: Int64
    private let progress: @Sendable (Int64) -> Void
    private var handle: FileHandle?
    private var continuation: CheckedContinuation<Void, Error>?
    private var written: Int64 = 0

    init(destination: URL, resumeOffset: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination; self.resumeOffset = resumeOffset; self.progress = progress
    }

    func start(_ task: URLSessionDataTask, _ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // 200 to a ranged request means the server ignored the range: start the file over.
        guard status == 206 || status == 200 else {
            finish(status == 416 ? nil : URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "Hugging Face answered with status \(status)."]))
            completionHandler(.cancel)
            return
        }
        do {
            if let http = response as? HTTPURLResponse {
                try HuggingFaceTransport.validateRange(http, offset: resumeOffset, localSize: ModelLibrary.size(of: destination))
            }
            if status == 200 || !FileManager.default.fileExists(atPath: destination.path) {
                FileManager.default.createFile(atPath: destination.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: destination)
            if status == 200 { try handle.truncate(atOffset: 0) } else { try handle.seekToEnd() }
            self.handle = handle
            completionHandler(.allow)
        } catch {
            finish(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
            written += Int64(data.count)
            progress(written)
        } catch {
            finish(error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) { finish(error) }

    private func finish(_ error: (any Error)?) {
        try? handle?.close(); handle = nil
        guard let continuation else { return }
        self.continuation = nil
        if let error { continuation.resume(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error) } else { continuation.resume() }
    }
}
