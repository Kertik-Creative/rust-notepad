import Darwin
import Foundation

public enum NotepadIpcMessage: Codable, Sendable {
    case activate
    case openFile(String)
    case mergeTab(title: String, path: String?, content: String)
}

public enum NotepadIpc {
    public static func defaultSocketPath() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("MacNotepad", isDirectory: true)
            .appendingPathComponent("ipc.sock")
    }

    public static func trySend(_ message: NotepadIpcMessage, socketURL: URL = defaultSocketPath()) -> Bool {
        guard let data = try? JSONEncoder().encode(message) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketURL.path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { cPtr in
                for i in 0..<pathBytes.count {
                    cPtr[i] = CChar(bitPattern: pathBytes[i])
                }
                cPtr[pathBytes.count] = 0
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else { return false }

        return data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

public final class NotepadIpcServer: @unchecked Sendable {
    private let socketURL: URL
    private let lock = NSLock()
    private var listenFd: Int32 = -1
    private var running = false
    private let acceptQueue = DispatchQueue(label: "com.macostools.MacNotepad.ipc.accept", qos: .utility)
    private let clientQueue = DispatchQueue(label: "com.macostools.MacNotepad.ipc.client", qos: .utility, attributes: .concurrent)
    private let onMessage: @Sendable (NotepadIpcMessage) -> Void

    public init(socketURL: URL = NotepadIpc.defaultSocketPath(), onMessage: @escaping @Sendable (NotepadIpcMessage) -> Void) {
        self.socketURL = socketURL
        self.onMessage = onMessage
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        lock.unlock()

        let dir = socketURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        unlink(socketURL.path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketURL.path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            Darwin.close(fd)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { cPtr in
                for i in 0..<pathBytes.count {
                    cPtr[i] = CChar(bitPattern: pathBytes[i])
                }
                cPtr[pathBytes.count] = 0
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return
        }
        chmod(socketURL.path, 0o600)

        lock.lock()
        listenFd = fd
        running = true
        lock.unlock()

        acceptQueue.async { [weak self] in
            while let self = self, self.isRunning() {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 {
                    if !self.isRunning() { break }
                    if errno == EINTR { continue }
                    break
                }
                self.clientQueue.async { [weak self] in
                    self?.handleClient(client)
                }
            }
        }
    }

    private func handleClient(_ client: Int32) {
        defer { Darwin.close(client) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buf = [UInt8](repeating: 0, count: 4096)
        var payload = Data()
        while payload.count < 512 * 1024 {
            let n = Darwin.read(client, &buf, buf.count)
            if n <= 0 { break }
            payload.append(contentsOf: buf[0..<n])
        }
        if let msg = try? JSONDecoder().decode(NotepadIpcMessage.self, from: payload) {
            self.onMessage(msg)
        }
    }

    public func stop() {
        lock.lock()
        let fdToClose = listenFd
        listenFd = -1
        let wasRunning = running
        running = false
        lock.unlock()

        if fdToClose >= 0 {
            Darwin.shutdown(fdToClose, SHUT_RDWR)
            Darwin.close(fdToClose)
        }
        if wasRunning || fdToClose >= 0 {
            unlink(socketURL.path)
        }
    }

    deinit {
        stop()
    }
}
