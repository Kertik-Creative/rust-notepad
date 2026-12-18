import Darwin
import Foundation

/// Read-only memory-mapped file backing for zero-copy huge-file viewing.
public final class MappedFile: @unchecked Sendable {
    public let pointer: UnsafePointer<UInt8>
    public let count: Int

    private init(pointer: UnsafePointer<UInt8>, count: Int) {
        self.pointer = pointer
        self.count = count
    }

    deinit {
        munmap(UnsafeMutableRawPointer(mutating: pointer), count)
    }

    public var bufferPointer: UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: pointer, count: count)
    }

    public static func open(url: URL) throws -> MappedFile? {
        let fd = Darwin.open(url.path, O_RDONLY)
        if fd < 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(errno))
            ])
        }
        defer { Darwin.close(fd) }

        var st = stat()
        if fstat(fd, &st) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(errno))
            ])
        }

        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL), userInfo: [
                NSLocalizedDescriptionKey: "Cannot memory-map non-regular file: \(url.lastPathComponent)"
            ])
        }

        let size = Int(st.st_size)
        if size <= 0 {
            return nil
        }

        let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
        if mapped == MAP_FAILED || mapped == nil {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(errno))
            ])
        }

        let typed = mapped!.bindMemory(to: UInt8.self, capacity: size)
        return MappedFile(pointer: typed, count: size)
    }
}
