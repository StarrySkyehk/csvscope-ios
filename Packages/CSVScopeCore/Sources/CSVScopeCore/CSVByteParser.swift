import Foundation

/// Byte-level RFC 4180 CSV parser.
///
/// Safety guarantee: structural ASCII bytes (`,` 0x2C, `\t` 0x09, `;` 0x3B, `"` 0x22,
/// `\n` 0x0A, `\r` 0x0D) never collide with UTF-8 continuation bytes (0x80–0xBF) or
/// GBK/GB18030 multi-byte trail bytes (0x40–0xFE, 0x30–0x39).
public enum CSVByteParser {
    /// Hard per-field safety cap (2 MB) to guard against malformed unclosed quotes.
    public static let maxFieldBytes = 2 * 1024 * 1024

    /// Parses a single row byte slice into decoded `String` fields.
    /// Trailing `\r`/`\n` are stripped automatically.
    public static func parseRow(
        _ rawBytes: UnsafeRawBufferPointer,
        delimiter: CSVDelimiter,
        encoding: DetectedEncoding,
        maxDisplayCharsPerField: Int? = nil
    ) -> [String] {
        var end = rawBytes.count
        while end > 0 && (rawBytes[end - 1] == 0x0A || rawBytes[end - 1] == 0x0D) {
            end -= 1
        }
        guard end > 0 else { return [""] }

        let delim = delimiter.rawValue
        var fields: [String] = []
        fields.reserveCapacity(16)

        var i = 0
        while i <= end {
            if i == end {
                // Only reached after a trailing delimiter
                fields.append("")
                break
            }

            let b = rawBytes[i]
            if b == 0x22 { // Quoted field
                i += 1
                var needsUnescape = false
                let fieldStart = i
                var fieldEnd = i
                var closed = false

                while i < end {
                    if rawBytes[i] == 0x22 {
                        if i + 1 < end && rawBytes[i + 1] == 0x22 {
                            needsUnescape = true
                            i += 2
                            continue
                        }
                        fieldEnd = i
                        i += 1
                        closed = true
                        break
                    }
                    if i - fieldStart >= maxFieldBytes {
                        fieldEnd = i
                        break
                    }
                    i += 1
                }

                if !closed {
                    fieldEnd = i
                }

                // Skip any unexpected characters after closing quote until delimiter
                while i < end && rawBytes[i] != delim {
                    i += 1
                }

                let decoded = decodeField(
                    rawBytes,
                    start: fieldStart,
                    end: fieldEnd,
                    needsUnescape: needsUnescape,
                    encoding: encoding,
                    maxChars: maxDisplayCharsPerField
                )
                fields.append(decoded)

                if i < end && rawBytes[i] == delim {
                    i += 1
                    continue
                } else {
                    break
                }
            } else { // Unquoted field
                let fieldStart = i
                while i < end && rawBytes[i] != delim && (i - fieldStart < maxFieldBytes) {
                    i += 1
                }
                let decoded = decodeField(
                    rawBytes,
                    start: fieldStart,
                    end: i,
                    needsUnescape: false,
                    encoding: encoding,
                    maxChars: maxDisplayCharsPerField
                )
                fields.append(decoded)

                if i < end && rawBytes[i] == delim {
                    i += 1
                    continue
                } else {
                    break
                }
            }
        }

        return fields
    }

    public static func parseRow(
        _ data: Data,
        delimiter: CSVDelimiter,
        encoding: DetectedEncoding,
        maxDisplayCharsPerField: Int? = nil
    ) -> [String] {
        data.withUnsafeBytes {
            parseRow($0, delimiter: delimiter, encoding: encoding, maxDisplayCharsPerField: maxDisplayCharsPerField)
        }
    }

    /// Parses only a single column's decoded string from a raw row slice without allocating strings for other columns.
    public static func extractField(
        at targetColumn: Int,
        in rawBytes: UnsafeRawBufferPointer,
        delimiter: CSVDelimiter,
        encoding: DetectedEncoding
    ) -> String? {
        guard targetColumn >= 0 else { return nil }
        var end = rawBytes.count
        while end > 0 && (rawBytes[end - 1] == 0x0A || rawBytes[end - 1] == 0x0D) {
            end -= 1
        }
        guard end > 0 else { return targetColumn == 0 ? "" : nil }

        let delim = delimiter.rawValue
        var currentCol = 0
        var i = 0

        while i <= end {
            if i == end {
                return currentCol == targetColumn ? "" : nil
            }

            if rawBytes[i] == 0x22 {
                i += 1
                let fieldStart = i
                var fieldEnd = i
                var needsUnescape = false
                var closed = false

                while i < end {
                    if rawBytes[i] == 0x22 {
                        if i + 1 < end && rawBytes[i + 1] == 0x22 {
                            needsUnescape = true
                            i += 2
                            continue
                        }
                        fieldEnd = i
                        i += 1
                        closed = true
                        break
                    }
                    if i - fieldStart >= maxFieldBytes {
                        fieldEnd = i
                        break
                    }
                    i += 1
                }
                if !closed { fieldEnd = i }

                while i < end && rawBytes[i] != delim {
                    i += 1
                }

                if currentCol == targetColumn {
                    return decodeField(
                        rawBytes,
                        start: fieldStart,
                        end: fieldEnd,
                        needsUnescape: needsUnescape,
                        encoding: encoding,
                        maxChars: nil
                    )
                }
            } else {
                let fieldStart = i
                while i < end && rawBytes[i] != delim && (i - fieldStart < maxFieldBytes) {
                    i += 1
                }
                if currentCol == targetColumn {
                    return decodeField(
                        rawBytes,
                        start: fieldStart,
                        end: i,
                        needsUnescape: false,
                        encoding: encoding,
                        maxChars: nil
                    )
                }
            }

            if i < end && rawBytes[i] == delim {
                i += 1
                currentCol += 1
            } else {
                break
            }
        }

        return nil
    }

    public static func extractField(
        at targetColumn: Int,
        in data: Data,
        delimiter: CSVDelimiter,
        encoding: DetectedEncoding
    ) -> String? {
        data.withUnsafeBytes {
            extractField(at: targetColumn, in: $0, delimiter: delimiter, encoding: encoding)
        }
    }

    /// Escapes a single field according to RFC 4180 when exporting CSV.
    public static func escapeField(_ value: String, delimiter: CSVDelimiter) -> String {
        let sep = delimiter.character
        let needsQuotes = value.contains(sep) || value.contains("\"") || value.contains("\n") || value.contains("\r")
        guard needsQuotes else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    public static func formatRow(_ fields: [String], delimiter: CSVDelimiter, lineEnding: LineEnding) -> String {
        fields.map { escapeField($0, delimiter: delimiter) }
            .joined(separator: String(delimiter.character))
            + lineEnding.rawTerminator
    }

    private static func decodeField(
        _ rawBytes: UnsafeRawBufferPointer,
        start: Int,
        end: Int,
        needsUnescape: Bool,
        encoding: DetectedEncoding,
        maxChars: Int?
    ) -> String {
        guard end > start else { return "" }
        let slice = UnsafeRawBufferPointer(rebasing: rawBytes[start..<end])

        let effectiveSlice: Data?
        if needsUnescape {
            var buf = [UInt8]()
            buf.reserveCapacity(slice.count)
            var k = 0
            let len = slice.count
            while k < len {
                let c = slice[k]
                if c == 0x22 && k + 1 < len && slice[k + 1] == 0x22 {
                    buf.append(0x22)
                    k += 2
                } else {
                    buf.append(c)
                    k += 1
                }
            }
            effectiveSlice = Data(buf)
        } else {
            effectiveSlice = nil
        }

        let str: String
        if let unescaped = effectiveSlice {
            str = EncodingDetector.decode(unescaped, encoding: encoding)
        } else {
            str = EncodingDetector.decode(slice, encoding: encoding)
        }

        if let maxChars = maxChars, str.count > maxChars {
            return String(str.prefix(maxChars)) + "…"
        }
        return str
    }
}
