import Foundation

public enum DelimiterDetector {
    /// Scores comma, tab, and semicolon on a sample prefix using RFC 4180 quote-aware column consistency.
    public static func detect(sample: Data, encoding: DetectedEncoding) -> CSVDelimiter {
        let bomOffset = encoding.bomLength
        guard sample.count > bomOffset else { return .comma }

        var bestDelimiter: CSVDelimiter = .comma
        var bestScore: Double = -1.0

        sample.withUnsafeBytes { raw in
            let slice = UnsafeRawBufferPointer(rebasing: raw[bomOffset...])
            for candidate in CSVDelimiter.allCases {
                let score = scoreDelimiter(candidate.rawValue, in: slice)
                if score > bestScore {
                    bestScore = score
                    bestDelimiter = candidate
                }
            }
        }

        return bestDelimiter
    }

    /// Detects dominant line ending in the sample prefix.
    public static func detectLineEnding(sample: Data) -> LineEnding {
        var crlf = 0
        var lf = 0
        var cr = 0

        sample.withUnsafeBytes { raw in
            var i = 0
            let n = raw.count
            while i < n {
                let b = raw[i]
                if b == 0x0D {
                    if i + 1 < n && raw[i + 1] == 0x0A {
                        crlf += 1
                        i += 2
                        continue
                    } else {
                        cr += 1
                    }
                } else if b == 0x0A {
                    lf += 1
                }
                i += 1
            }
        }

        let types = (crlf > 0 ? 1 : 0) + (lf > 0 ? 1 : 0) + (cr > 0 ? 1 : 0)
        if types == 0 { return .lf }
        if types > 1 { return .mixed }
        if crlf > 0 { return .crlf }
        if cr > 0 { return .cr }
        return .lf
    }

    private static func scoreDelimiter(_ delimiter: UInt8, in bytes: UnsafeRawBufferPointer) -> Double {
        var columnCounts: [Int] = []
        columnCounts.reserveCapacity(64)

        var inQuotes = false
        var currentCols = 1
        var sawContent = false
        var i = 0
        let n = bytes.count
        let maxLines = 50

        while i < n && columnCounts.count < maxLines {
            let b = bytes[i]
            if b == 0x22 { // '"'
                if inQuotes && i + 1 < n && bytes[i + 1] == 0x22 {
                    i += 2
                    sawContent = true
                    continue
                }
                inQuotes.toggle()
                sawContent = true
                i += 1
                continue
            }

            if !inQuotes {
                if b == delimiter {
                    currentCols += 1
                    sawContent = true
                } else if b == 0x0A { // '\n'
                    if sawContent {
                        columnCounts.append(currentCols)
                    }
                    currentCols = 1
                    sawContent = false
                } else if b == 0x0D { // '\r'
                    if sawContent {
                        columnCounts.append(currentCols)
                    }
                    currentCols = 1
                    sawContent = false
                    if i + 1 < n && bytes[i + 1] == 0x0A {
                        i += 1
                    }
                } else {
                    sawContent = true
                }
            }
            i += 1
        }

        if sawContent && columnCounts.isEmpty {
            columnCounts.append(currentCols)
        }

        guard !columnCounts.isEmpty else { return 0 }

        // Mode frequency
        var freq: [Int: Int] = [:]
        for c in columnCounts {
            freq[c, default: 0] += 1
        }
        guard let (modeCols, modeCount) = freq.max(by: { $0.value < $1.value }) else {
            return 0
        }
        if modeCols <= 1 {
            return 0
        }

        let consistency = Double(modeCount) / Double(columnCounts.count)
        let lineConfidence = min(1.0, Double(columnCounts.count) / 5.0)
        // Prefer high consistency and multi-column structure; slight tie-break bonus for reasonable column counts
        return consistency * consistency * lineConfidence * 100.0 + min(Double(modeCols), 20.0) * 0.25
    }
}
