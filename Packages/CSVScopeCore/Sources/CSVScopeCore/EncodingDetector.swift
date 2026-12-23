import Foundation

public enum EncodingDetector {
    /// Detects text encoding from a sample prefix (recommended 64 KB).
    public static func detect(sample: Data) -> DetectedEncoding {
        let bytes = [UInt8](sample)
        if bytes.isEmpty {
            return .utf8
        }

        // 1. Check BOM headers
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            return .utf8BOM
        }
        if bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE {
            return .utf16LE
        }
        if bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF {
            return .utf16BE
        }

        // 2. Strict UTF-8 state machine (allowing truncated trailing sequence up to 3 bytes)
        let utf8Result = validateUTF8(bytes)
        if utf8Result.isValid {
            return utf8Result.sawNonASCII ? .utf8 : .ascii
        }

        // 3. Validate GBK / GB18030 byte patterns
        if isLikelyGB18030(bytes) {
            return .gb18030
        }

        return .utf8
    }

    /// Decodes raw bytes with the chosen encoding, with graceful replacement fallback.
    public static func decode(_ bytes: UnsafeRawBufferPointer, encoding: DetectedEncoding) -> String {
        guard !bytes.isEmpty else { return "" }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), count: bytes.count, deallocator: .none)
        if let decoded = String(data: data, encoding: encoding.stringEncoding) {
            return decoded
        }
        // Fallback: try UTF-8 lossy decoding
        if encoding == .utf8 || encoding == .utf8BOM || encoding == .ascii {
            return String(decoding: bytes, as: UTF8.self)
        }
        // Fallback for GBK with truncated trailing byte or invalid sequence
        if encoding == .gb18030 {
            let trimmedCount = max(0, bytes.count - 1)
            if trimmedCount > 0 {
                let trimmed = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), count: trimmedCount, deallocator: .none)
                if let decoded = String(data: trimmed, encoding: encoding.stringEncoding) {
                    return decoded
                }
            }
            return decodeGBKLobby(bytes)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func decode(_ data: Data, encoding: DetectedEncoding) -> String {
        data.withUnsafeBytes { decode($0, encoding: encoding) }
    }

    /// Encodes a literal string into the file's raw byte representation for fast-path byte search.
    public static func encode(_ string: String, encoding: DetectedEncoding) -> Data? {
        string.data(using: encoding.stringEncoding)
    }

    private static func validateUTF8(_ bytes: [UInt8]) -> (isValid: Bool, sawNonASCII: Bool) {
        var i = 0
        let count = bytes.count
        var sawNonASCII = false

        while i < count {
            let b = bytes[i]
            if b < 0x80 {
                i += 1
                continue
            }
            sawNonASCII = true

            // Determine sequence length
            let length: Int
            if b >= 0xC2 && b <= 0xDF {
                length = 2
            } else if b >= 0xE0 && b <= 0xEF {
                length = 3
            } else if b >= 0xF0 && b <= 0xF4 {
                length = 4
            } else {
                return (false, true)
            }

            // Truncated sequence right at end of sample buffer is allowed
            if i + length > count {
                for j in (i + 1)..<count {
                    if (bytes[j] & 0xC0) != 0x80 {
                        return (false, true)
                    }
                }
                return (true, true)
            }

            let b1 = bytes[i + 1]
            if (b1 & 0xC0) != 0x80 { return (false, true) }

            if length == 3 {
                if b == 0xE0 && b1 < 0xA0 { return (false, true) } // overlong
                if b == 0xED && b1 >= 0xA0 { return (false, true) } // surrogate
                if (bytes[i + 2] & 0xC0) != 0x80 { return (false, true) }
            } else if length == 4 {
                if b == 0xF0 && b1 < 0x90 { return (false, true) } // overlong
                if b == 0xF4 && b1 >= 0x90 { return (false, true) } // > U+10FFFF
                if (bytes[i + 2] & 0xC0) != 0x80 || (bytes[i + 3] & 0xC0) != 0x80 {
                    return (false, true)
                }
            }

            i += length
        }

        return (true, sawNonASCII)
    }

    private static func isLikelyGB18030(_ bytes: [UInt8]) -> Bool {
        var i = 0
        let count = bytes.count
        var validMultiBytePairs = 0
        var invalidBytes = 0

        while i < count {
            let b = bytes[i]
            if b < 0x80 {
                i += 1
                continue
            }
            if b >= 0x81 && b <= 0xFE {
                if i + 1 >= count { break } // truncated tail
                let b1 = bytes[i + 1]
                // 2-byte GBK/GB18030 sequence
                if (b1 >= 0x40 && b1 <= 0x7E) || (b1 >= 0x80 && b1 <= 0xFE) {
                    validMultiBytePairs += 1
                    i += 2
                    continue
                }
                // 4-byte GB18030 sequence
                if b1 >= 0x30 && b1 <= 0x39 && i + 3 < count {
                    let b2 = bytes[i + 2]
                    let b3 = bytes[i + 3]
                    if b2 >= 0x81 && b2 <= 0xFE && b3 >= 0x30 && b3 <= 0x39 {
                        validMultiBytePairs += 1
                        i += 4
                        continue
                    }
                }
                invalidBytes += 1
                i += 1
            } else {
                invalidBytes += 1
                i += 1
            }
        }

        guard validMultiBytePairs > 0 else { return false }
        let ratio = Double(validMultiBytePairs) / Double(validMultiBytePairs + invalidBytes)
        return ratio >= 0.85
    }

    private static func decodeGBKLobby(_ bytes: UnsafeRawBufferPointer) -> String {
        let gbk = DetectedEncoding.gb18030.stringEncoding
        var result = ""
        result.reserveCapacity(bytes.count)
        var i = 0
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if b < 0x80 {
                result.append(Character(UnicodeScalar(b)))
                i += 1
            } else if b >= 0x81 && b <= 0xFE && i + 1 < n {
                let b1 = bytes[i + 1]
                if (b1 >= 0x40 && b1 <= 0x7E) || (b1 >= 0x80 && b1 <= 0xFE) {
                    let pair = Data([b, b1])
                    if let s = String(data: pair, encoding: gbk) {
                        result.append(s)
                    } else {
                        result.append("\u{FFFD}")
                    }
                    i += 2
                } else if b1 >= 0x30 && b1 <= 0x39 && i + 3 < n {
                    let quad = Data([b, b1, bytes[i + 2], bytes[i + 3]])
                    if let s = String(data: quad, encoding: gbk) {
                        result.append(s)
                    } else {
                        result.append("\u{FFFD}")
                    }
                    i += 4
                } else {
                    result.append("\u{FFFD}")
                    i += 1
                }
            } else {
                result.append("\u{FFFD}")
                i += 1
            }
        }
        return result
    }
}
