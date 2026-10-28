import Foundation

/// Calls `onChange` after the file at `url` is modified, replaced, or recreated.
/// Atomic saves swap the inode, so the descriptor is reopened after each delete or rename.
final class FileWatcher: @unchecked Sendable {
    private let url: URL
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.rick.file-watcher")
    private var source: (any DispatchSourceFileSystemObject)?
    private var pending: DispatchWorkItem?

    init(url: URL, onChange: @escaping @Sendable () -> Void) {
        self.url = url; self.onChange = onChange
        queue.async { self.arm() }
    }

    deinit { source?.cancel() }

    private func arm() {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else {
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.arm() }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, let current = self.source else { return }
            if !current.data.isDisjoint(with: [.delete, .rename]) { current.cancel(); self.source = nil; self.arm() }
            self.schedule()
        }
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.resume()
        schedule()
    }

    private func schedule() {
        pending?.cancel()
        let item = DispatchWorkItem { [onChange] in onChange() }
        pending = item
        queue.asyncAfter(deadline: .now() + 0.1, execute: item)
    }
}
