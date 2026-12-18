import Darwin
import Foundation

/// Watches a single file for external modifications via DispatchSource.
public final class FileWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var suppressUntil: Date = .distantPast
    private let onExternalChange: () -> Void

    public init(url: URL, onExternalChange: @escaping () -> Void) {
        self.onExternalChange = onExternalChange
        startWatching(url: url)
    }

    public func suppressBriefly(seconds: TimeInterval = 0.6) {
        suppressUntil = Date().addingTimeInterval(seconds)
    }

    private func startWatching(url: URL) {
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        self.fd = fd

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: .main
        )
        src.setEventHandler { [weak self] in
            guard let self = self else { return }
            if Date() < self.suppressUntil { return }
            self.onExternalChange()
        }
        src.setCancelHandler { [fd] in
            Darwin.close(fd)
        }
        self.source = src
        src.resume()
    }

    public func stop() {
        source?.cancel()
        source = nil
        fd = -1
    }

    deinit {
        stop()
    }
}
