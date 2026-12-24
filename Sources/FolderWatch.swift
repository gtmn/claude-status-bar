import Foundation

// Calls `onChange` on the main thread when a file in the folder is added, replaced or removed, so the app
// doesn't have to keep looking. Changes within `delay` are bundled: a hook's write is two (temp file, rename).
final class FolderWatch {
    private let path: String, delay: Double
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var inode: UInt64 = 0
    private var pending = false

    init(_ path: String, delay: Double = 0.05, onChange: @escaping () -> Void) {
        (self.path, self.delay, self.onChange) = (path, delay, onChange)
        check()
    }

    deinit { source?.cancel() }

    // Call now and then: the watch holds on to the folder itself, so one that was missing or made anew
    // has to be opened again.
    func check() {
        var st = stat()
        let now = stat(path, &st) == 0 ? UInt64(st.st_ino) : 0
        guard now != inode || (now != 0 && source == nil) else { return }
        source?.cancel()
        (source, inode) = (nil, now)
        let fd = now == 0 ? -1 : open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        s.setEventHandler { [weak self] in self?.changed() }
        s.setCancelHandler { close(fd) }
        s.resume()
        source = s
    }

    private func changed() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.pending = false
            self?.onChange()
        }
    }
}
