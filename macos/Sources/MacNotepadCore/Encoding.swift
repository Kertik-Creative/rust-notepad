import Foundation

public enum TextEncoding: String, Codable, CaseIterable, Sendable {
    case utf8 = "UTF-8"
    case utf8Bom = "UTF-8 BOM"
    case utf16Le = "UTF-16 LE"
    case utf16Be = "UTF-16 BE"

    public var label: String { rawValue }

    public func next() -> TextEncoding {
        switch self {
        case .utf8: return .utf8Bom
        case .utf8Bom: return .utf16Le
        case .utf16Le: return .utf16Be
        case .utf16Be: return .utf8
        }
    }
}

public enum LineEnding: String, Codable, CaseIterable, Sendable {
    case lf = "LF"
    case crlf = "CRLF"

    public var label: String { rawValue }

    public var stringValue: String {
        switch self {
        case .lf: return "\n"
        case .crlf: return "\r\n"
        }
    }

    public func toggled() -> LineEnding {
        self == .lf ? .crlf : .lf
    }
}

public enum EncodingUtil {
    /// Detects BOM or BOM-less UTF-16 heuristic on prefix bytes, returning `(encoding, bomByteLength)`.
    public static func detectEncoding(_ bytes: UnsafeBufferPointer<UInt8>) -> (TextEncoding, Int) {
        let count = bytes.count
        if count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return (.utf8Bom, 3)
        }
        if count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return (.utf16Le, 2)
        }
        if count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return (.utf16Be, 2)
        }

        let sampleLen = min(count, 512)
        if sampleLen >= 4 {
            var evenZeros = 0
            var oddZeros = 0
            for i in 0..<sampleLen {
                if bytes[i] == 0 {
                    if i % 2 == 0 {
                        evenZeros += 1
                    } else {
                        oddZeros += 1
                    }
                }
            }
            if oddZeros > sampleLen / 6 && evenZeros == 0 {
                return (.utf16Le, 0)
            }
            if evenZeros > sampleLen / 6 && oddZeros == 0 {
                return (.utf16Be, 0)
            }
        }
        return (.utf8, 0)
    }

    public static func detectEncoding(_ data: Data) -> (TextEncoding, Int) {
        data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            return detectEncoding(buf)
        }
    }

    public static func detectLineEnding(in bytes: UnsafeBufferPointer<UInt8>) -> LineEnding {
        let limit = min(bytes.count, 4096)
        var sawLf = false
        for i in 0..<limit {
            if bytes[i] == 0x0A { // '\n'
                if i > 0 && bytes[i - 1] == 0x0D { // '\r'
                    return .crlf
                }
                sawLf = true
            }
        }
        return sawLf ? .lf : .lf
    }

    public static func detectLineEnding(in string: String) -> LineEnding {
        if string.contains("\r\n") {
            return .crlf
        }
        return .lf
    }

    public static func decodeBytes(_ bytes: UnsafeBufferPointer<UInt8>, encoding: TextEncoding, bomLen: Int) -> String {
        guard bomLen < bytes.count else { return "" }
        let slice = UnsafeBufferPointer(rebasing: bytes[bomLen...])
        switch encoding {
        case .utf8, .utf8Bom:
            return String(decoding: slice, as: UTF8.self)
        case .utf16Le:
            let pairCount = slice.count / 2
            var units = [UInt16]()
            units.reserveCapacity(pairCount)
            for i in 0..<pairCount {
                let lo = UInt16(slice[i * 2])
                let hi = UInt16(slice[i * 2 + 1]) << 8
                units.append(lo | hi)
            }
            return String(decoding: units, as: UTF16.self)
        case .utf16Be:
            let pairCount = slice.count / 2
            var units = [UInt16]()
            units.reserveCapacity(pairCount)
            for i in 0..<pairCount {
                let hi = UInt16(slice[i * 2]) << 8
                let lo = UInt16(slice[i * 2 + 1])
                units.append(hi | lo)
            }
            return String(decoding: units, as: UTF16.self)
        }
    }

    public static func encodeText(_ text: String, encoding: TextEncoding) -> Data {
        switch encoding {
        case .utf8:
            return Data(text.utf8)
        case .utf8Bom:
            var out = Data([0xEF, 0xBB, 0xBF])
            out.append(contentsOf: text.utf8)
            return out
        case .utf16Le:
            var out = Data([0xFF, 0xFE])
            out.reserveCapacity(2 + text.utf16.count * 2)
            for unit in text.utf16 {
                out.append(UInt8(unit & 0xFF))
                out.append(UInt8((unit >> 8) & 0xFF))
            }
            return out
        case .utf16Be:
            var out = Data([0xFE, 0xFF])
            out.reserveCapacity(2 + text.utf16.count * 2)
            for unit in text.utf16 {
                out.append(UInt8((unit >> 8) & 0xFF))
                out.append(UInt8(unit & 0xFF))
            }
            return out
        }
    }
}
