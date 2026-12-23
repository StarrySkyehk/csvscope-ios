import Foundation

/// Binary sidecar index (`rows.idx`) providing O(1) random row byte-range lookups.
///
/// Format (all integers little-endian):
/// - Header (32 bytes):
///   - [0..<4]:   magic `"CSVR"` (0x43, 0x53, 0x56, 0x52)
///   - [4..<8]:   version (UInt32 = 1)
///   - [8..<16]:  totalIndexedRows (UInt64)
///   - [16..<24]: dataStartOffset (UInt64)
///   - [24..<32]: fileEndOffset (UInt64)
/// - Body: blocks of 64 rows, each 264 bytes:
///   - baseOffset (UInt64, 8 bytes)
///   - deltas (64 * UInt32, 256 bytes) where rowOffset = baseOffset + deltas[slot]
///
/// Memory footprint for 1,000,000 rows: ~4.13 MB on disk; read on demand in small chunks.
public final class SparseRowIndex: @unchecked Sendable {
    public static let magic: [UInt8] = [0x43, 0x53, 0x56, 0x52] // "CSVR"
    public static let version: UInt32 = 1
    public static let headerSize = 32
    public static let rowsPerBlock = 64
    public static let blockSize = 8 + rowsPerBlock * 4 // 264 bytes

    public let fileURL: URL
    public let totalRows: UInt64
    public let dataStartOffset: UInt64
    public let fileEndOffset: UInt64

    private let fd: Int32
    private let lock = NSLock()
    private var isClosed = false

    // Tiny single-block cache avoids redundant syscalls during sequential grid fills
    private var cachedBlockIndex: UInt64 = .max
    private var cachedBaseOffset: UInt64 = 0
    private var cachedDeltas = [UInt32](repeating: 0, count: SparseRowIndex.rowsPerBlock)

    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        let descriptor = fileURL.path.withCString { Darwin.open($0, O_RDONLY) }
        guard descriptor >= 0 else {
            throw CSVScopeError.indexCorrupted("无法打开 rows.idx")
        }
        self.fd = descriptor

        var header = [UInt8](repeating: 0, count: Self.headerSize)
        let n = pread(descriptor, &header, Self.headerSize, 0)
        guard n == Self.headerSize else {
            Darwin.close(descriptor)
            throw CSVScopeError.indexCorrupted("rows.idx 文件头过短")
        }

        guard Array(header[0..<4]) == Self.magic else {
            Darwin.close(descriptor)
            throw CSVScopeError.indexCorrupted("rows.idx 魔数不匹配")
        }
        let ver = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian }
        guard ver == Self.version else {
            Darwin.close(descriptor)
            throw CSVScopeError.indexCorrupted("rows.idx 版本不兼容 (\(ver))")
        }
        self.totalRows = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian }
        self.dataStartOffset = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt64.self).littleEndian }
        self.fileEndOffset = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt64.self).littleEndian }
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

    /// Returns the exact `[start, end)` byte range of `rowIndex` in the original CSV file.
    public func byteRange(for rowIndex: UInt64) throws -> ByteRange {
        guard rowIndex < totalRows else {
            throw CSVScopeError.rowOutOfRange(rowIndex)
        }
        lock.lock()
        defer { lock.unlock() }

        let start = try readOffsetUnlocked(rowIndex)
        let end: UInt64
        if rowIndex + 1 < totalRows {
            end = try readOffsetUnlocked(rowIndex + 1)
        } else {
            end = fileEndOffset
        }
        return ByteRange(start: start, end: max(start, end))
    }

    private func readOffsetUnlocked(_ rowIndex: UInt64) throws -> UInt64 {
        let blockIdx = rowIndex / UInt64(Self.rowsPerBlock)
        let slot = Int(rowIndex % UInt64(Self.rowsPerBlock))

        if blockIdx != cachedBlockIndex {
            let filePos = off_t(UInt64(Self.headerSize) + blockIdx * UInt64(Self.blockSize))
            var buf = [UInt8](repeating: 0, count: Self.blockSize)
            let readBytes = pread(fd, &buf, Self.blockSize, filePos)
            guard readBytes == Self.blockSize else {
                throw CSVScopeError.indexCorrupted("读取索引块 \(blockIdx) 失败")
            }
            cachedBaseOffset = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self).littleEndian }
            buf.withUnsafeBytes { raw in
                for s in 0..<Self.rowsPerBlock {
                    cachedDeltas[s] = raw.loadUnaligned(fromByteOffset: 8 + s * 4, as: UInt32.self).littleEndian
                }
            }
            cachedBlockIndex = blockIdx
        }

        return cachedBaseOffset + UInt64(cachedDeltas[slot])
    }
}

public enum SparseRowIndexer {
    public struct BuildResult: Sendable {
        public let indexURL: URL
        public let totalRows: UInt64
        public let dataStartOffset: UInt64
        public let fileEndOffset: UInt64
    }

    /// Streams the entire CSV file in 1 MB chunks, respecting RFC 4180 quotes, and writes `rows.idx`.
    /// Calls `onProgress(indexedRows, bytesScanned, totalBytes)` periodically.
    public static func buildIndex(
        reader: ChunkedFileReader,
        startOffset: UInt64,
        outputURL: URL,
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (UInt64, UInt64, UInt64) -> Void)? = nil
    ) throws -> BuildResult {
        let fm = FileManager.default
        let dir = outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let tmpURL = outputURL.appendingPathExtension("tmp")
        if fm.fileExists(atPath: tmpURL.path) {
            try? fm.removeItem(at: tmpURL)
        }
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw CSVScopeError.writeFailed("无法创建临时索引文件 \(tmpURL.path)")
        }
        let handle = try FileHandle(forWritingTo: tmpURL)
        defer { try? handle.close() }

        // Placeholder 32-byte header
        try handle.write(contentsOf: Data(count: SparseRowIndex.headerSize))

        let chunkSize = 1024 * 1024 // 1 MB
        var readOffset = startOffset
        let fileSize = reader.fileSize

        var inQuotes = false
        var pendingCR = false
        var rowStartOffset = startOffset
        var hasRowStarted = false
        var totalRows: UInt64 = 0

        var blockBase: UInt64 = 0
        var blockDeltas = [UInt32](repeating: 0, count: SparseRowIndex.rowsPerBlock)
        var blockCount = 0
        var writeBuffer = Data()
        writeBuffer.reserveCapacity(SparseRowIndex.blockSize * 128)

        func flushBlock() throws {
            guard blockCount > 0 else { return }
            var baseLE = blockBase.littleEndian
            withUnsafeBytes(of: &baseLE) { writeBuffer.append(contentsOf: $0) }
            for s in 0..<SparseRowIndex.rowsPerBlock {
                var deltaLE = (s < blockCount ? blockDeltas[s] : 0).littleEndian
                withUnsafeBytes(of: &deltaLE) { writeBuffer.append(contentsOf: $0) }
            }
            blockCount = 0
            if writeBuffer.count >= SparseRowIndex.blockSize * 128 {
                try handle.write(contentsOf: writeBuffer)
                writeBuffer.removeAll(keepingCapacity: true)
            }
        }

        func appendRowOffset(_ offset: UInt64) throws {
            if blockCount == 0 {
                blockBase = offset
            }
            let diff = offset &- blockBase
            if diff > UInt64(UInt32.max) {
                // Start a fresh block safely (padding unused slots only happens if a single 64-row block > 4 GB)
                throw CSVScopeError.indexCorrupted("单个 64 行块超过 4 GB 偏移上限")
            }
            blockDeltas[blockCount] = UInt32(diff)
            blockCount += 1
            totalRows += 1
            if blockCount == SparseRowIndex.rowsPerBlock {
                try flushBlock()
            }
        }

        var lastProgressBytes: UInt64 = startOffset
        let progressInterval: UInt64 = 2 * 1024 * 1024

        while readOffset < fileSize {
            if isCancelled() {
                try? handle.close()
                try? fm.removeItem(at: tmpURL)
                throw CSVScopeError.cancelled
            }

            let chunk = try reader.read(offset: readOffset, length: chunkSize)
            if chunk.isEmpty { break }

            try chunk.withUnsafeBytes { raw in
                let count = raw.count
                var i = 0
                while i < count {
                    let absPos = readOffset + UInt64(i)
                    let b = raw[i]

                    if pendingCR {
                        pendingCR = false
                        if b == 0x0A { // complete CRLF
                            if !inQuotes {
                                rowStartOffset = absPos + 1
                                hasRowStarted = false
                                i += 1
                                continue
                            }
                        } else if !inQuotes {
                            rowStartOffset = absPos
                            hasRowStarted = false
                        }
                    }

                    if !hasRowStarted {
                        rowStartOffset = absPos
                        hasRowStarted = true
                        try appendRowOffset(rowStartOffset)
                    }

                    if b == 0x22 { // '"'
                        inQuotes.toggle()
                    } else if !inQuotes {
                        if b == 0x0A { // LF
                            rowStartOffset = absPos + 1
                            hasRowStarted = false
                        } else if b == 0x0D { // CR (might be CRLF)
                            pendingCR = true
                            rowStartOffset = absPos + 1
                            hasRowStarted = false
                        }
                    }
                    i += 1
                }
            }

            readOffset += UInt64(chunk.count)
            if let onProgress = onProgress, readOffset - lastProgressBytes >= progressInterval {
                lastProgressBytes = readOffset
                onProgress(totalRows, readOffset, fileSize)
            }
        }

        try flushBlock()
        if !writeBuffer.isEmpty {
            try handle.write(contentsOf: writeBuffer)
        }

        // Write real header at offset 0
        var header = Data(capacity: SparseRowIndex.headerSize)
        header.append(contentsOf: SparseRowIndex.magic)
        var verLE = SparseRowIndex.version.littleEndian
        var rowsLE = totalRows.littleEndian
        var startLE = startOffset.littleEndian
        var endLE = fileSize.littleEndian
        withUnsafeBytes(of: &verLE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &rowsLE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &startLE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &endLE) { header.append(contentsOf: $0) }

        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header)
        try handle.synchronize()
        try handle.close()

        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        try fm.moveItem(at: tmpURL, to: outputURL)

        onProgress?(totalRows, fileSize, fileSize)

        return BuildResult(
            indexURL: outputURL,
            totalRows: totalRows,
            dataStartOffset: startOffset,
            fileEndOffset: fileSize
        )
    }

    /// Reads the first logical row's byte end offset starting from `startOffset` (handles BOM & quoted newlines).
    public static func firstRowEndOffset(reader: ChunkedFileReader, startOffset: UInt64) throws -> (rowEnd: UInt64, nextStart: UInt64) {
        let chunk = try reader.read(offset: startOffset, length: min(1024 * 1024, Int(clamping: reader.fileSize - startOffset)))
        if chunk.isEmpty { return (startOffset, startOffset) }

        return chunk.withUnsafeBytes { raw in
            var inQuotes = false
            var i = 0
            let n = raw.count
            while i < n {
                let b = raw[i]
                if b == 0x22 {
                    if inQuotes && i + 1 < n && raw[i + 1] == 0x22 {
                        i += 2
                        continue
                    }
                    inQuotes.toggle()
                } else if !inQuotes {
                    if b == 0x0A {
                        return (startOffset + UInt64(i), startOffset + UInt64(i + 1))
                    } else if b == 0x0D {
                        let next = (i + 1 < n && raw[i + 1] == 0x0A) ? i + 2 : i + 1
                        return (startOffset + UInt64(i), startOffset + UInt64(next))
                    }
                }
                i += 1
            }
            return (startOffset + UInt64(n), startOffset + UInt64(n))
        }
    }
}
