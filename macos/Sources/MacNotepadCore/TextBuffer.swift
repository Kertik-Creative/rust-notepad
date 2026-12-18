import Darwin
import Foundation

public enum PieceSource: Sendable {
    case original
    case add
}

public struct Piece: Sendable, Equatable {
    public var source: PieceSource
    public var start: Int
    public var length: Int

    public init(source: PieceSource, start: Int, length: Int) {
        self.source = source
        self.start = start
        self.length = length
    }
}

public struct UndoEntry: Sendable {
    public var pieces: [Piece]
    public var totalBytes: Int
    public var cursor: Int
}

public enum TextBacking: @unchecked Sendable {
    case empty
    case owned([UInt8])
    case mapped(file: MappedFile, bomLen: Int)

    var originalCount: Int {
        switch self {
        case .empty:
            return 0
        case .owned(let bytes):
            return bytes.count
        case .mapped(let file, let bomLen):
            return max(0, file.count - bomLen)
        }
    }

    func withOriginalBytes<R>(_ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        switch self {
        case .empty:
            return body(UnsafeBufferPointer<UInt8>(start: nil, count: 0))
        case .owned(let bytes):
            return bytes.withUnsafeBufferPointer(body)
        case .mapped(let file, let bomLen):
            let buf = file.bufferPointer
            if bomLen >= buf.count {
                return body(UnsafeBufferPointer<UInt8>(start: nil, count: 0))
            }
            return body(UnsafeBufferPointer(rebasing: buf[bomLen...]))
        }
    }
}

/// Piece-table text buffer supporting zero-copy memory-mapped huge files and background line indexing.
public final class TextBuffer: @unchecked Sendable {
    private static let initialLineScanLimit = 4096
    public static let mappedThresholdBytes = 4 * 1024 * 1024

    public var backing: TextBacking
    public var addBuf: [UInt8]
    public var pieces: [Piece]
    public var totalBytes: Int
    public var lineStarts: [Int]
    public var fullyIndexed: Bool
    public var encoding: TextEncoding
    public var lineEnding: LineEnding
    public var dirty: Bool

    private var undoStack: [UndoEntry] = []
    private var redoStack: [UndoEntry] = []

    public init() {
        self.backing = .empty
        self.addBuf = []
        self.pieces = []
        self.totalBytes = 0
        self.lineStarts = [0]
        self.fullyIndexed = true
        self.encoding = .utf8
        self.lineEnding = .lf
        self.dirty = false
    }

    public convenience init(string: String) {
        self.init()
        let bytes = Array(string.utf8)
        self.lineEnding = EncodingUtil.detectLineEnding(in: string)
        if !bytes.isEmpty {
            self.backing = .owned(bytes)
            self.pieces = [Piece(source: .original, start: 0, length: bytes.count)]
            self.totalBytes = bytes.count
        }
        rebuildLineIndexFull()
    }

    public static func openMapped(url: URL) throws -> TextBuffer {
        let fd = Darwin.open(url.path, O_RDONLY)
        if fd < 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(errno))
            ])
        }

        var st = stat()
        if fstat(fd, &st) != 0 {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(err))
            ])
        }

        guard (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL), userInfo: [
                NSLocalizedDescriptionKey: "Cannot open non-regular file: \(url.lastPathComponent)"
            ])
        }

        let size = Int(st.st_size)
        if size <= 0 {
            Darwin.close(fd)
            return TextBuffer()
        }

        if size <= Self.mappedThresholdBytes {
            var bytes = [UInt8](repeating: 0, count: size)
            var totalRead = 0
            while totalRead < size {
                let n = bytes.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress!.advanced(by: totalRead), size - totalRead)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    Darwin.close(fd)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                        NSLocalizedDescriptionKey: String(cString: strerror(err))
                    ])
                }
                if n == 0 { break }
                totalRead += n
            }
            Darwin.close(fd)

            if totalRead == 0 {
                return TextBuffer()
            }
            if totalRead < bytes.count {
                bytes.removeSubrange(totalRead..<bytes.count)
            }

            let (encoding, bomLen) = bytes.withUnsafeBufferPointer { EncodingUtil.detectEncoding($0) }
            if encoding == .utf16Le || encoding == .utf16Be {
                let decoded = bytes.withUnsafeBufferPointer {
                    EncodingUtil.decodeBytes($0, encoding: encoding, bomLen: bomLen)
                }
                let tb = TextBuffer(string: decoded)
                tb.encoding = encoding
                tb.dirty = false
                return tb
            }

            let contentBytes = bomLen > 0 ? Array(bytes[min(bomLen, bytes.count)...]) : bytes
            let tb = TextBuffer()
            tb.backing = contentBytes.isEmpty ? .empty : .owned(contentBytes)
            tb.encoding = encoding
            if !contentBytes.isEmpty {
                tb.pieces = [Piece(source: .original, start: 0, length: contentBytes.count)]
            }
            tb.totalBytes = contentBytes.count
            tb.performInitialLineScan()
            return tb
        }

        Darwin.close(fd)
        guard let mapped = try MappedFile.open(url: url) else {
            return TextBuffer()
        }
        let buf = mapped.bufferPointer
        let (encoding, bomLen) = EncodingUtil.detectEncoding(buf)

        if encoding == .utf16Le || encoding == .utf16Be {
            let decoded = EncodingUtil.decodeBytes(buf, encoding: encoding, bomLen: bomLen)
            let tb = TextBuffer(string: decoded)
            tb.encoding = encoding
            tb.dirty = false
            return tb
        }

        let tb = TextBuffer()
        tb.backing = .mapped(file: mapped, bomLen: bomLen)
        tb.encoding = encoding
        let contentLen = max(0, buf.count - bomLen)
        if contentLen > 0 {
            tb.pieces = [Piece(source: .original, start: 0, length: contentLen)]
        }
        tb.totalBytes = contentLen
        tb.performInitialLineScan()
        return tb
    }

    private func performInitialLineScan() {
        backing.withOriginalBytes { orig in
            lineEnding = EncodingUtil.detectLineEnding(in: orig)
            var starts: [Int] = [0]
            var i = 0
            while i < orig.count {
                if orig[i] == 0x0A { // '\n'
                    starts.append(i + 1)
                    if starts.count >= Self.initialLineScanLimit {
                        i += 1
                        break
                    }
                }
                i += 1
            }
            lineStarts = starts
            fullyIndexed = (i >= orig.count)
        }
    }

    /// Scans full original mapped bytes on a background thread when `!fullyIndexed`.
    public func scanMappedLineStarts() -> [Int] {
        backing.withOriginalBytes { orig in
            var starts: [Int] = [0]
            starts.reserveCapacity(max(64, orig.count / 40))
            for i in 0..<orig.count {
                if orig[i] == 0x0A {
                    starts.append(i + 1)
                }
            }
            return starts
        }
    }

    public func applyBackgroundLineStarts(_ starts: [Int]) {
        guard !dirty, addBuf.isEmpty, !starts.isEmpty else { return }
        self.lineStarts = starts
        self.fullyIndexed = true
    }

    public func cloneForBackgroundScan() -> TextBuffer {
        let copy = TextBuffer()
        copy.backing = backing
        copy.totalBytes = totalBytes
        copy.encoding = encoding
        copy.lineEnding = lineEnding
        return copy
    }

    public var lineCount: Int {
        max(1, lineStarts.count)
    }

    public func lineRange(lineIndex: Int) -> Range<Int> {
        guard !lineStarts.isEmpty else { return 0..<0 }
        let idx = min(max(0, lineIndex), lineStarts.count - 1)
        let start = lineStarts[idx]
        let end = (idx + 1 < lineStarts.count) ? lineStarts[idx + 1] : totalBytes
        return start..<max(start, end)
    }

    /// Extracts text for a range of bytes `[start..<end]`.
    public func textInRange(_ range: Range<Int>) -> String {
        let clampedStart = min(max(0, range.lowerBound), totalBytes)
        let clampedEnd = min(max(clampedStart, range.upperBound), totalBytes)
        if clampedStart >= clampedEnd {
            return ""
        }
        var out = [UInt8]()
        out.reserveCapacity(clampedEnd - clampedStart)
        var pos = 0
        backing.withOriginalBytes { orig in
            addBuf.withUnsafeBufferPointer { add in
                for piece in pieces {
                    let pieceEnd = pos + piece.length
                    if pieceEnd <= clampedStart {
                        pos = pieceEnd
                        continue
                    }
                    if pos >= clampedEnd {
                        break
                    }
                    let overlapStart = max(clampedStart, pos) - pos
                    let overlapEnd = min(clampedEnd, pieceEnd) - pos
                    let srcStart = piece.start + overlapStart
                    let srcLen = overlapEnd - overlapStart
                    switch piece.source {
                    case .original:
                        if srcStart + srcLen <= orig.count {
                            out.append(contentsOf: orig[srcStart..<(srcStart + srcLen)])
                        }
                    case .add:
                        if srcStart + srcLen <= add.count {
                            out.append(contentsOf: add[srcStart..<(srcStart + srcLen)])
                        }
                    }
                    pos = pieceEnd
                }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Returns line text with trailing `\r` and `\n` stripped.
    public func lineText(lineIndex: Int) -> String {
        let range = lineRange(lineIndex: lineIndex)
        var text = textInRange(range)
        while text.last == "\n" || text.last == "\r" {
            text.removeLast()
        }
        return text
    }

    public func fullText() -> String {
        textInRange(0..<totalBytes)
    }

    public func byteAt(_ offset: Int) -> UInt8? {
        guard offset >= 0 && offset < totalBytes else { return nil }
        var pos = 0
        for piece in pieces {
            let pieceEnd = pos + piece.length
            if offset < pieceEnd {
                let local = offset - pos
                switch piece.source {
                case .original:
                    return backing.withOriginalBytes { orig in
                        let idx = piece.start + local
                        return idx < orig.count ? orig[idx] : nil
                    }
                case .add:
                    let idx = piece.start + local
                    return idx < addBuf.count ? addBuf[idx] : nil
                }
            }
            pos = pieceEnd
        }
        return nil
    }

    public func snapToCharBoundary(_ offset: Int) -> Int {
        var off = min(max(0, offset), totalBytes)
        while off > 0, let b = byteAt(off), (b & 0xC0) == 0x80 {
            off -= 1
        }
        return off
    }

    public func prevCharOffset(_ offset: Int) -> Int {
        var off = snapToCharBoundary(offset)
        if off <= 0 { return 0 }
        if off >= 2, byteAt(off - 1) == 0x0A, byteAt(off - 2) == 0x0D {
            return off - 2
        }
        off -= 1
        while off > 0, let b = byteAt(off), (b & 0xC0) == 0x80 {
            off -= 1
        }
        return off
    }

    public func nextCharOffset(_ offset: Int) -> Int {
        var off = snapToCharBoundary(offset)
        if off >= totalBytes { return totalBytes }
        if byteAt(off) == 0x0D, off + 1 < totalBytes, byteAt(off + 1) == 0x0A {
            return off + 2
        }
        off += 1
        while off < totalBytes, let b = byteAt(off), (b & 0xC0) == 0x80 {
            off += 1
        }
        return off
    }

    public func offsetToLineCol(_ offset: Int) -> (line: Int, colBytes: Int) {
        let clamped = min(max(0, offset), totalBytes)
        var lo = 0
        var hi = lineStarts.count
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= clamped {
                lo = mid
            } else {
                hi = mid
            }
        }
        return (lo, clamped - lineStarts[lo])
    }

    public func lineColToOffset(line: Int, colBytes: Int) -> Int {
        let clampedLine = min(max(0, line), lineStarts.count - 1)
        let start = lineStarts[clampedLine]
        let lineStr = lineText(lineIndex: clampedLine)
        let lineBytes = lineStr.utf8.count
        let clampedCol = min(max(0, colBytes), lineBytes)
        return snapToCharBoundary(start + clampedCol)
    }

    private func pushUndo(cursor: Int) {
        undoStack.append(UndoEntry(pieces: pieces, totalBytes: totalBytes, cursor: cursor))
        redoStack.removeAll(keepingCapacity: true)
    }

    @discardableResult
    public func insert(offset: Int, text: String, cursorForUndo: Int? = nil) -> Int {
        let insBytes = Array(text.utf8)
        let off = snapToCharBoundary(offset)
        if insBytes.isEmpty { return off }

        pushUndo(cursor: cursorForUndo ?? off)

        let addStart = addBuf.count
        addBuf.append(contentsOf: insBytes)
        let newPiece = Piece(source: .add, start: addStart, length: insBytes.count)

        var nextPieces = [Piece]()
        nextPieces.reserveCapacity(pieces.count + 2)
        var pos = 0
        var inserted = false

        for piece in pieces {
            let pieceEnd = pos + piece.length
            if !inserted && off <= pieceEnd {
                if off <= pos {
                    nextPieces.append(newPiece)
                    nextPieces.append(piece)
                } else if off == pieceEnd {
                    nextPieces.append(piece)
                    nextPieces.append(newPiece)
                } else {
                    let leftLen = off - pos
                    let rightLen = piece.length - leftLen
                    nextPieces.append(Piece(source: piece.source, start: piece.start, length: leftLen))
                    nextPieces.append(newPiece)
                    nextPieces.append(Piece(source: piece.source, start: piece.start + leftLen, length: rightLen))
                }
                inserted = true
            } else {
                nextPieces.append(piece)
            }
            pos = pieceEnd
        }

        if !inserted {
            nextPieces.append(newPiece)
        }

        pieces = coalescePieces(nextPieces)
        totalBytes += insBytes.count
        dirty = true
        rebuildLineIndexFull()
        return off + insBytes.count
    }

    @discardableResult
    public func delete(range: Range<Int>, cursorForUndo: Int? = nil) -> Int {
        let start = snapToCharBoundary(range.lowerBound)
        let end = snapToCharBoundary(range.upperBound)
        if start >= end { return start }

        pushUndo(cursor: cursorForUndo ?? end)

        var nextPieces = [Piece]()
        nextPieces.reserveCapacity(pieces.count + 1)
        var pos = 0

        for piece in pieces {
            let pieceEnd = pos + piece.length
            if pieceEnd <= start || pos >= end {
                nextPieces.append(piece)
            } else {
                if pos < start {
                    nextPieces.append(Piece(source: piece.source, start: piece.start, length: start - pos))
                }
                if pieceEnd > end {
                    let trim = end - pos
                    nextPieces.append(Piece(source: piece.source, start: piece.start + trim, length: pieceEnd - end))
                }
            }
            pos = pieceEnd
        }

        pieces = coalescePieces(nextPieces)
        totalBytes -= (end - start)
        dirty = true
        rebuildLineIndexFull()
        return start
    }

    @discardableResult
    public func replace(range: Range<Int>, with text: String, cursorForUndo: Int? = nil) -> Int {
        let start = snapToCharBoundary(range.lowerBound)
        let end = snapToCharBoundary(range.upperBound)
        if start >= end {
            return insert(offset: start, text: text, cursorForUndo: cursorForUndo)
        }
        let insBytes = Array(text.utf8)
        if insBytes.isEmpty {
            return delete(range: start..<end, cursorForUndo: cursorForUndo)
        }

        pushUndo(cursor: cursorForUndo ?? end)

        let addStart = addBuf.count
        addBuf.append(contentsOf: insBytes)
        let newPiece = Piece(source: .add, start: addStart, length: insBytes.count)

        var nextPieces = [Piece]()
        nextPieces.reserveCapacity(pieces.count + 2)
        var pos = 0
        var inserted = false

        for piece in pieces {
            let pieceEnd = pos + piece.length
            if pieceEnd <= start {
                nextPieces.append(piece)
            } else if pos >= end {
                if !inserted {
                    nextPieces.append(newPiece)
                    inserted = true
                }
                nextPieces.append(piece)
            } else {
                if pos < start {
                    nextPieces.append(Piece(source: piece.source, start: piece.start, length: start - pos))
                }
                if !inserted {
                    nextPieces.append(newPiece)
                    inserted = true
                }
                if pieceEnd > end {
                    let trim = end - pos
                    nextPieces.append(Piece(source: piece.source, start: piece.start + trim, length: pieceEnd - end))
                }
            }
            pos = pieceEnd
        }

        if !inserted {
            nextPieces.append(newPiece)
        }

        pieces = coalescePieces(nextPieces)
        totalBytes = totalBytes - (end - start) + insBytes.count
        dirty = true
        rebuildLineIndexFull()
        return start + insBytes.count
    }

    private func coalescePieces(_ input: [Piece]) -> [Piece] {
        var out = [Piece]()
        out.reserveCapacity(input.count)
        for p in input where p.length > 0 {
            if let last = out.last, last.source == p.source, last.start + last.length == p.start {
                out[out.count - 1].length += p.length
            } else {
                out.append(p)
            }
        }
        return out
    }

    public func undo(currentCursor: Int) -> Int? {
        guard let entry = undoStack.popLast() else { return nil }
        let savedCursor = snapToCharBoundary(currentCursor)
        redoStack.append(UndoEntry(pieces: pieces, totalBytes: totalBytes, cursor: savedCursor))
        pieces = entry.pieces
        totalBytes = entry.totalBytes
        dirty = true
        rebuildLineIndexFull()
        return snapToCharBoundary(entry.cursor)
    }

    public func redo(currentCursor: Int) -> Int? {
        guard let entry = redoStack.popLast() else { return nil }
        let savedCursor = snapToCharBoundary(currentCursor)
        undoStack.append(UndoEntry(pieces: pieces, totalBytes: totalBytes, cursor: savedCursor))
        pieces = entry.pieces
        totalBytes = entry.totalBytes
        dirty = true
        rebuildLineIndexFull()
        return snapToCharBoundary(entry.cursor)
    }

    public func rebuildLineIndexFull() {
        var starts: [Int] = [0]
        var pos = 0
        backing.withOriginalBytes { orig in
            addBuf.withUnsafeBufferPointer { add in
                for piece in pieces {
                    switch piece.source {
                    case .original:
                        let end = min(piece.start + piece.length, orig.count)
                        for i in piece.start..<end {
                            if orig[i] == 0x0A {
                                starts.append(pos + (i - piece.start) + 1)
                            }
                        }
                    case .add:
                        let end = min(piece.start + piece.length, add.count)
                        for i in piece.start..<end {
                            if add[i] == 0x0A {
                                starts.append(pos + (i - piece.start) + 1)
                            }
                        }
                    }
                    pos += piece.length
                }
            }
        }
        lineStarts = starts
        fullyIndexed = true
    }

    public func convertLineEnding(to target: LineEnding) {
        let current = fullText()
        let normalized = current.replacingOccurrences(of: "\r\n", with: "\n")
        let converted = (target == .crlf) ? normalized.replacingOccurrences(of: "\n", with: "\r\n") : normalized
        lineEnding = target
        if converted == current { return }

        pushUndo(cursor: 0)
        let bytes = Array(converted.utf8)
        let start = addBuf.count
        addBuf.append(contentsOf: bytes)
        pieces = bytes.isEmpty ? [] : [Piece(source: .add, start: start, length: bytes.count)]
        totalBytes = bytes.count
        dirty = true
        rebuildLineIndexFull()
    }

    public func findNext(query: String, fromOffset: Int, regex: Bool) -> Range<Int>? {
        guard !query.isEmpty, totalBytes > 0 else { return nil }
        let text = fullText()
        let clampedByte = snapToCharBoundary(fromOffset)
        let startIdx = text.utf8.index(text.startIndex, offsetBy: clampedByte, limitedBy: text.endIndex) ?? text.endIndex

        if regex {
            guard let re = try? NSRegularExpression(pattern: query, options: [.caseInsensitive]) else {
                return nil
            }
            let ns = text as NSString
            let utf16Start = String(text[..<startIdx]).utf16.count
            let tailRange = NSRange(location: utf16Start, length: ns.length - utf16Start)
            if let match = re.firstMatch(in: text, range: tailRange),
               let swiftRange = Range(match.range, in: text) {
                return byteRange(of: swiftRange, in: text)
            }
            let headRange = NSRange(location: 0, length: utf16Start)
            if let match = re.firstMatch(in: text, range: headRange),
               let swiftRange = Range(match.range, in: text) {
                return byteRange(of: swiftRange, in: text)
            }
            return nil
        } else {
            if let found = text.range(of: query, options: [.caseInsensitive], range: startIdx..<text.endIndex) {
                return byteRange(of: found, in: text)
            }
            if let found = text.range(of: query, options: [.caseInsensitive], range: text.startIndex..<startIdx) {
                return byteRange(of: found, in: text)
            }
            return nil
        }
    }

    @discardableResult
    public func replaceAll(query: String, replacement: String, regex: Bool) -> Int {
        guard !query.isEmpty else { return 0 }
        let text = fullText()
        let replacedText: String
        let count: Int

        if regex {
            guard let re = try? NSRegularExpression(pattern: query, options: [.caseInsensitive]) else {
                return 0
            }
            let fullNs = NSRange(location: 0, length: (text as NSString).length)
            count = re.numberOfMatches(in: text, range: fullNs)
            if count == 0 { return 0 }
            replacedText = re.stringByReplacingMatches(in: text, range: fullNs, withTemplate: replacement)
        } else {
            var c = 0
            var searchStart = text.startIndex
            while let r = text.range(of: query, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                c += 1
                searchStart = r.upperBound
            }
            if c == 0 { return 0 }
            count = c
            replacedText = text.replacingOccurrences(of: query, with: replacement, options: [.caseInsensitive])
        }

        pushUndo(cursor: 0)
        let bytes = Array(replacedText.utf8)
        let addStart = addBuf.count
        addBuf.append(contentsOf: bytes)
        pieces = bytes.isEmpty ? [] : [Piece(source: .add, start: addStart, length: bytes.count)]
        totalBytes = bytes.count
        dirty = true
        rebuildLineIndexFull()
        return count
    }

    public func save(to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = fullText()
        let encoded = EncodingUtil.encodeText(text, encoding: encoding)
        try encoded.write(to: url, options: .atomic)
        dirty = false
    }

    private func byteRange(of range: Range<String.Index>, in text: String) -> Range<Int> {
        let lower = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
        let upper = text.utf8.distance(from: text.startIndex, to: range.upperBound)
        return lower..<upper
    }
}
