import Darwin
import Foundation

/// Watches a single file for external modifications via DispatchSource.
public final class FileWatcher {
    private let url: URL
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var suppressUntil: Date = .distantPast
    private var isStopped: Bool = false
    private let onExternalChange: () -> Void

    public init(url: URL, onExternalChange: @escaping () -> Void) {
        self.url = url
        self.onExternalChange = onExternalChange
        startWatching(url: url)
    }

    public func suppressBriefly(seconds: TimeInterval = 0.6) {
        suppressUntil = Date().addingTimeInterval(seconds)
    }

    private func startWatching(url: URL) {
        guard !isStopped else { return }
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        self.fd = fd

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: .main
        )
        src.setEventHandler { [weak self, weak src] in
            guard let self = self, let src = src, !self.isStopped else { return }
            let flags = src.data
            let suppressed = Date() < self.suppressUntil
            if flags.contains(.rename) || flags.contains(.delete) {
                self.reattachToPath()
            }
            if !suppressed {
                self.onExternalChange()
            }
        }
        src.setCancelHandler { [fd] in
            Darwin.close(fd)
        }
        self.source = src
        src.resume()
    }

    private func reattachToPath() {
        cancelCurrentSource()
        guard !isStopped else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            startWatching(url: url)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                guard let self = self, !self.isStopped, self.source == nil else { return }
                if FileManager.default.fileExists(atPath: self.url.path) {
                    self.startWatching(url: self.url)
                }
            }
        }
    }

    private func cancelCurrentSource() {
        source?.cancel()
        source = nil
        fd = -1
    }

    public func stop() {
        isStopped = true
        cancelCurrentSource()
    }

    deinit {
        stop()
    }
}
