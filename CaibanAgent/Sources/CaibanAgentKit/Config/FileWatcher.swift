import Foundation

/// Tells when one file changes, without polling: a kernel event on the file itself (an edit in
/// place) and on its folder (the file replaced by rename, which is how editors and atomic writes
/// save). Replaces the mouse bridge's "stat mouse.conf every 2 s" and the "read ok_mode on every press".
public final class FileWatcher {
    private let path: String
    private let queue: DispatchQueue
    private let onChange: () -> Void
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?

    public init(path: String, queue: DispatchQueue, onChange: @escaping () -> Void) {
        self.path = path
        self.queue = queue
        self.onChange = onChange
        queue.async { [weak self] in self?.arm() }
    }

    public func cancel() { queue.async { [self] in sources.forEach { $0.cancel() }; sources = [] } }

    private func arm() {
        sources.forEach { $0.cancel() }
        sources = []
        for target in [path, (path as NSString).deletingLastPathComponent] {
            let fd = open(target, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete, .attrib], queue: queue)
            source.setEventHandler { [weak self] in self?.changed() }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    private func changed() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.arm()          // the file may be a new inode now
            self.onChange()
        }
        pending = item
        queue.asyncAfter(deadline: .now() + .milliseconds(120), execute: item)
    }
}
