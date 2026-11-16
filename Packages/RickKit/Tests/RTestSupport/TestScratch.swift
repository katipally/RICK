import Foundation

/// Where a test run keeps the files and folders it has no teardown for. The folder goes when the run ends, so the temporary directory is left as it was.
public enum TestScratch {
    public static let root: URL = {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rick-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        atexit { TestScratch.clear() }
        return folder
    }()

    public static func url(_ name: String) -> URL { root.appending(path: name) }

    /// A test may leave a folder read-only or a file locked against change; both come off first so the removal cannot fail.
    private static func clear() {
        let walker = FileManager.default.enumerator(atPath: root.path)
        while let item = walker?.nextObject() as? String {
            let path = root.appending(path: item).path
            _ = lchflags(path, 0)
            _ = lchmod(path, 0o700)
        }
        try? FileManager.default.removeItem(at: root)
    }
}
