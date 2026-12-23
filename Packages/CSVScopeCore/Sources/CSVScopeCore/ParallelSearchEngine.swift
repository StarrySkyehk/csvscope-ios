import Foundation

/// Disk-backed search hits file (`search_hits.idx`) storing compact 6-byte packed entries.
/// Keeps memory flat even when a query produces hundreds of thousands of matches.
public final class SearchHitStore: @unchecked Sendable {
    public static let magic: [UInt8] = [0x43, 0x53, 0x56, 0x48] // "CSVH"
    public static let entrySize = 6 // UInt32 rawRow + UInt16 colIndex
    public static let headerSize = 16

    public let fileURL: URL
    public private(set) var count: Int
    private let fd: Int32
    private let lock = NSLock()
    private var isClosed = false

    public init(fileURL: URL, count: Int) throws {
        self.fileURL = fileURL
        self.count = count
        let descriptor = fileURL.path.withCString { Darwin.open($0, O_RDONLY) }
        guard descriptor >= 0 else {
            throw CSVScopeError.indexCorrupted("无法打开 search_hits.idx")
        }
        self.fd = descriptor
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if !isClosed {
            Darwin.close(fd)
            isClosed = true
        }
    }

    public func hit(at index: Int) -> SearchHit? {
        guard index >= 0 && index < count else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var buf = [UInt8](repeating: 0, count: Self.entrySize)
        let offset = off_t(Self.headerSize + index * Self.entrySize)
        guard pread(fd, &buf, Self.entrySize, offset) == Self.entrySize else { return nil }
        return buf.withUnsafeBytes { raw in
            let row = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
            let col = raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self).littleEndian
            return SearchHit(rawRowIndex: row, columnIndex: col)
        }
    }
}

public enum ParallelSearchEngine {
    public struct SearchProgress: Sendable {
        public let scannedRows: UInt64
        public let totalRows: UInt64
        public let matchCount: Int
        public let firstHit: SearchHit?
        public let isComplete: Bool
    }

    /// Streams through all rows using `SparseRowIndex`, supporting:
    /// - Fast raw-byte literal search (no full-file UTF-8/GBK decoding)
    /// - Case-insensitive & regex search
    /// - Full-row or single-column search
    /// - Immediate first-hit callback for instant jump UX
    /// - Cooperative cancellation
    public static func search(
        query: SearchQuery,
        reader: ChunkedFileReader,
        rowIndex: SparseRowIndex,
        encoding: DetectedEncoding,
        delimiter: CSVDelimiter,
        outputURL: URL,
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (SearchProgress) -> Void
    ) throws -> Int {
        guard !query.text.isEmpty else { return 0 }

        // Compile regex upfront if needed so invalid patterns fail immediately
        let compiledRegex: NSRegularExpression?
        if query.mode == .regex {
            var options: NSRegularExpression.Options = []
            if !query.caseSensitive {
                options.insert(.caseInsensitive)
            }
            do {
                compiledRegex = try NSRegularExpression(pattern: query.text, options: options)
            } catch {
                throw CSVScopeError.invalidRegex(error.localizedDescription)
            }
        } else {
            compiledRegex = nil
        }

        // Fast-path byte pattern for case-sensitive literal full-row search
        let fastLiteralBytes: [UInt8]?
        if query.mode == .literal && query.caseSensitive && query.columnIndex == nil,
           let encoded = EncodingDetector.encode(query.text, encoding: encoding), !encoded.isEmpty {
            fastLiteralBytes = [UInt8](encoded)
        } else {
            fastLiteralBytes = nil
        }

        let fm = FileManager.default
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmpURL = outputURL.appendingPathExtension("tmp")
        if fm.fileExists(atPath: tmpURL.path) { try? fm.removeItem(at: tmpURL) }
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw CSVScopeError.writeFailed("无法创建搜索命中文件")
        }

        let handle = try FileHandle(forWritingTo: tmpURL)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(count: SearchHitStore.headerSize))

        let totalRows = rowIndex.totalRows
        var totalMatches = 0
        var firstHit: SearchHit?
        var writeBuf = Data()
        writeBuf.reserveCapacity(SearchHitStore.entrySize * 1024)

        let loweredNeedle = query.caseSensitive ? query.text : query.text.lowercased()
        let batchRows = 256
        var r: UInt64 = 0
        var lastReportRow: UInt64 = 0

        func recordHit(row: UInt64, col: UInt16) throws {
            guard row <= UInt64(UInt32.max) else { return }
            let hit = SearchHit(rawRowIndex: UInt32(row), columnIndex: col)
            if firstHit == nil {
                firstHit = hit
                // Immediately notify UI so user sees jump + highlight right away
                onProgress(SearchProgress(
                    scannedRows: row + 1,
                    totalRows: totalRows,
                    matchCount: 1,
                    firstHit: hit,
                    isComplete: false
                ))
            }
            var rowLE = hit.rawRowIndex.littleEndian
            var colLE = hit.columnIndex.littleEndian
            withUnsafeBytes(of: &rowLE) { writeBuf.append(contentsOf: $0) }
            withUnsafeBytes(of: &colLE) { writeBuf.append(contentsOf: $0) }
            totalMatches += 1

            if writeBuf.count >= SearchHitStore.entrySize * 4096 {
                try handle.write(contentsOf: writeBuf)
                writeBuf.removeAll(keepingCapacity: true)
            }
        }

        while r < totalRows {
            if isCancelled() {
                try? handle.close()
                try? fm.removeItem(at: tmpURL)
                throw CSVScopeError.cancelled
            }

            let batchEnd = min(totalRows, r + UInt64(batchRows))
            let firstRange = try rowIndex.byteRange(for: r)
            let lastRange = try rowIndex.byteRange(for: batchEnd - 1)
            let batchData = try reader.readRange(ByteRange(start: firstRange.start, end: lastRange.end))
            let baseStart = firstRange.start

            try batchData.withUnsafeBytes { batchRaw in
                var cur = r
                while cur < batchEnd {
                    let rowRange = try rowIndex.byteRange(for: cur)
                    let relStart = Int(clamping: rowRange.start - baseStart)
                    let relEnd = Int(clamping: rowRange.end - baseStart)
                    guard relStart >= 0, relEnd <= batchRaw.count, relEnd >= relStart else {
                        cur += 1
                        continue
                    }
                    let rowSlice = UnsafeRawBufferPointer(rebasing: batchRaw[relStart..<relEnd])

                    if let needleBytes = fastLiteralBytes {
                        if containsBytes(haystack: rowSlice, needle: needleBytes) {
                            // Pinpoint column index for highlighting
                            let fields = CSVByteParser.parseRow(rowSlice, delimiter: delimiter, encoding: encoding)
                            let col = fields.firstIndex(where: { $0.contains(query.text) }).map { UInt16(min($0, 65534)) } ?? SearchHit.anyColumn
                            try recordHit(row: cur, col: col)
                        }
                    } else if let targetCol = query.columnIndex {
                        if let field = CSVByteParser.extractField(at: targetCol, in: rowSlice, delimiter: delimiter, encoding: encoding),
                           matchesText(field, query: query, loweredNeedle: loweredNeedle, regex: compiledRegex) {
                            try recordHit(row: cur, col: UInt16(min(targetCol, 65534)))
                        }
                    } else {
                        let fields = CSVByteParser.parseRow(rowSlice, delimiter: delimiter, encoding: encoding)
                        for (colIdx, field) in fields.enumerated() {
                            if matchesText(field, query: query, loweredNeedle: loweredNeedle, regex: compiledRegex) {
                                try recordHit(row: cur, col: UInt16(min(colIdx, 65534)))
                                break
                            }
                        }
                    }

                    cur += 1
                }
            }

            r = batchEnd
            if r - lastReportRow >= 10_000 {
                lastReportRow = r
                onProgress(SearchProgress(
                    scannedRows: r,
                    totalRows: totalRows,
                    matchCount: totalMatches,
                    firstHit: firstHit,
                    isComplete: false
                ))
            }
        }

        if !writeBuf.isEmpty {
            try handle.write(contentsOf: writeBuf)
        }

        var header = Data(capacity: SearchHitStore.headerSize)
        header.append(contentsOf: SearchHitStore.magic)
        var verLE = UInt32(1).littleEndian
        var countLE = UInt64(totalMatches).littleEndian
        withUnsafeBytes(of: &verLE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &countLE) { header.append(contentsOf: $0) }

        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header)
        try handle.synchronize()
        try handle.close()

        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        try fm.moveItem(at: tmpURL, to: outputURL)

        onProgress(SearchProgress(
            scannedRows: totalRows,
            totalRows: totalRows,
            matchCount: totalMatches,
            firstHit: firstHit,
            isComplete: true
        ))

        return totalMatches
    }

    private static func matchesText(
        _ value: String,
        query: SearchQuery,
        loweredNeedle: String,
        regex: NSRegularExpression?
    ) -> Bool {
        if let regex = regex {
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            return regex.firstMatch(in: value, options: [], range: range) != nil
        }
        if query.caseSensitive {
            return value.contains(query.text)
        }
        return value.lowercased().contains(loweredNeedle)
    }

    private static func containsBytes(haystack: UnsafeRawBufferPointer, needle: [UInt8]) -> Bool {
        let nLen = needle.count
        let hLen = haystack.count
        guard nLen > 0, hLen >= nLen else { return false }
        let first = needle[0]
        let limit = hLen - nLen
        var i = 0
        while i <= limit {
            if haystack[i] == first {
                var matched = true
                for j in 1..<nLen {
                    if haystack[i + j] != needle[j] {
                        matched = false
                        break
                    }
                }
                if matched { return true }
            }
            i += 1
        }
        return false
    }
}
