import Foundation

/// Disk-backed `UInt32[]` row projection file used by both Filter (`filter.idx`) and Sort (`order.idx`).
public final class RowProjectionStore: @unchecked Sendable {
    public static let magic: [UInt8] = [0x43, 0x53, 0x56, 0x50] // "CSVP"
    public static let headerSize = 16

    public let fileURL: URL
    public let count: UInt64
    private let fd: Int32
    private let lock = NSLock()
    private var isClosed = false

    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        let descriptor = fileURL.path.withCString { Darwin.open($0, O_RDONLY) }
        guard descriptor >= 0 else {
            throw CSVScopeError.indexCorrupted("无法打开视图映射文件 \(fileURL.lastPathComponent)")
        }
        self.fd = descriptor
        var header = [UInt8](repeating: 0, count: Self.headerSize)
        guard pread(descriptor, &header, Self.headerSize, 0) == Self.headerSize,
              Array(header[0..<4]) == Self.magic else {
            Darwin.close(descriptor)
            throw CSVScopeError.indexCorrupted("视图映射文件格式无效")
        }
        self.count = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian }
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

    public func rawRowIndex(at displayIndex: UInt64) -> UInt64? {
        guard displayIndex < count else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var valLE: UInt32 = 0
        let pos = off_t(UInt64(Self.headerSize) + displayIndex * 4)
        let n = withUnsafeMutableBytes(of: &valLE) { pread(fd, $0.baseAddress, 4, pos) }
        guard n == 4 else { return nil }
        return UInt64(UInt32(littleEndian: valLE))
    }

    public static func write(rowIndices: [UInt32], to outputURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmpURL = outputURL.appendingPathExtension("tmp")
        if fm.fileExists(atPath: tmpURL.path) { try? fm.removeItem(at: tmpURL) }
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw CSVScopeError.writeFailed("无法创建映射文件")
        }
        let handle = try FileHandle(forWritingTo: tmpURL)
        defer { try? handle.close() }

        var header = Data(capacity: headerSize)
        header.append(contentsOf: magic)
        var verLE = UInt32(1).littleEndian
        var countLE = UInt64(rowIndices.count).littleEndian
        withUnsafeBytes(of: &verLE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &countLE) { header.append(contentsOf: $0) }
        try handle.write(contentsOf: header)

        var buf = Data()
        buf.reserveCapacity(4 * 4096)
        for idx in rowIndices {
            var v = idx.littleEndian
            withUnsafeBytes(of: &v) { buf.append(contentsOf: $0) }
            if buf.count >= 4 * 4096 {
                try handle.write(contentsOf: buf)
                buf.removeAll(keepingCapacity: true)
            }
        }
        if !buf.isEmpty {
            try handle.write(contentsOf: buf)
        }
        try handle.synchronize()
        try handle.close()

        if fm.fileExists(atPath: outputURL.path) { try fm.removeItem(at: outputURL) }
        try fm.moveItem(at: tmpURL, to: outputURL)
    }
}

public enum FilterEngine {
    /// Streams all rows and writes matching `UInt32` raw row indices into `outputURL`.
    public static func apply(
        conditions: [FilterCondition],
        reader: ChunkedFileReader,
        rowIndex: SparseRowIndex,
        encoding: DetectedEncoding,
        delimiter: CSVDelimiter,
        outputURL: URL,
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (UInt64, UInt64, UInt64) -> Void)? = nil
    ) throws -> UInt64 {
        let active = conditions.filter { !$0.op.requiresValue || !$0.value.isEmpty }
        guard !active.isEmpty else { return rowIndex.totalRows }

        // Precompile regexes and parse numeric thresholds once
        struct CompiledCondition {
            let condition: FilterCondition
            let loweredValue: String
            let numericValue: Double?
            let regex: NSRegularExpression?
        }

        let compiled: [CompiledCondition] = try active.map { cond in
            let regex: NSRegularExpression?
            if cond.op == .regex {
                var opts: NSRegularExpression.Options = []
                if !cond.caseSensitive { opts.insert(.caseInsensitive) }
                do {
                    regex = try NSRegularExpression(pattern: cond.value, options: opts)
                } catch {
                    throw CSVScopeError.invalidRegex(error.localizedDescription)
                }
            } else {
                regex = nil
            }
            return CompiledCondition(
                condition: cond,
                loweredValue: cond.caseSensitive ? cond.value : cond.value.lowercased(),
                numericValue: Double(cond.value.trimmingCharacters(in: .whitespaces)),
                regex: regex
            )
        }

        let fm = FileManager.default
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmpURL = outputURL.appendingPathExtension("tmp")
        if fm.fileExists(atPath: tmpURL.path) { try? fm.removeItem(at: tmpURL) }
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw CSVScopeError.writeFailed("无法创建筛选索引文件")
        }

        let handle = try FileHandle(forWritingTo: tmpURL)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(count: RowProjectionStore.headerSize))

        let totalRows = rowIndex.totalRows
        var matchCount: UInt64 = 0
        var writeBuf = Data()
        writeBuf.reserveCapacity(4 * 4096)

        let batchSize = 256
        var r: UInt64 = 0
        while r < totalRows {
            if isCancelled() {
                try? handle.close()
                try? fm.removeItem(at: tmpURL)
                throw CSVScopeError.cancelled
            }

            let batchEnd = min(totalRows, r + UInt64(batchSize))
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
                    let slice = UnsafeRawBufferPointer(rebasing: batchRaw[relStart..<relEnd])
                    let fields = CSVByteParser.parseRow(slice, delimiter: delimiter, encoding: encoding)

                    var allMatch = true
                    for cc in compiled {
                        let col = cc.condition.columnIndex
                        let value = (col >= 0 && col < fields.count) ? fields[col] : ""
                        let matched: Bool

                        switch cc.condition.op {
                        case .isEmpty:
                            matched = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        case .isNotEmpty:
                            matched = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        case .contains:
                            matched = cc.condition.caseSensitive
                                ? value.contains(cc.condition.value)
                                : value.lowercased().contains(cc.loweredValue)
                        case .notContains:
                            matched = cc.condition.caseSensitive
                                ? !value.contains(cc.condition.value)
                                : !value.lowercased().contains(cc.loweredValue)
                        case .equals:
                            matched = cc.condition.caseSensitive
                                ? value == cc.condition.value
                                : value.lowercased() == cc.loweredValue
                        case .notEquals:
                            matched = cc.condition.caseSensitive
                                ? value != cc.condition.value
                                : value.lowercased() != cc.loweredValue
                        case .greaterThan:
                            if let threshold = cc.numericValue, let n = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)), n.isFinite {
                                matched = n > threshold
                            } else {
                                matched = value.localizedStandardCompare(cc.condition.value) == .orderedDescending
                            }
                        case .lessThan:
                            if let threshold = cc.numericValue, let n = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)), n.isFinite {
                                matched = n < threshold
                            } else {
                                matched = value.localizedStandardCompare(cc.condition.value) == .orderedAscending
                            }
                        case .regex:
                            if let regex = cc.regex {
                                let rng = NSRange(value.startIndex..<value.endIndex, in: value)
                                matched = regex.firstMatch(in: value, options: [], range: rng) != nil
                            } else {
                                matched = false
                            }
                        }

                        if !matched {
                            allMatch = false
                            break
                        }
                    }

                    if allMatch && cur <= UInt64(UInt32.max) {
                        var v = UInt32(cur).littleEndian
                        withUnsafeBytes(of: &v) { writeBuf.append(contentsOf: $0) }
                        matchCount += 1
                        if writeBuf.count >= 4 * 4096 {
                            try handle.write(contentsOf: writeBuf)
                            writeBuf.removeAll(keepingCapacity: true)
                        }
                    }
                    cur += 1
                }
            }

            r = batchEnd
            if r % 10_000 == 0 {
                onProgress?(r, totalRows, matchCount)
            }
        }

        if !writeBuf.isEmpty {
            try handle.write(contentsOf: writeBuf)
        }

        var header = Data(capacity: RowProjectionStore.headerSize)
        header.append(contentsOf: RowProjectionStore.magic)
        var verLE = UInt32(1).littleEndian
        var countLE = matchCount.littleEndian
        withUnsafeBytes(of: &verLE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &countLE) { header.append(contentsOf: $0) }

        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header)
        try handle.synchronize()
        try handle.close()

        if fm.fileExists(atPath: outputURL.path) { try fm.removeItem(at: outputURL) }
        try fm.moveItem(at: tmpURL, to: outputURL)

        onProgress?(totalRows, totalRows, matchCount)
        return matchCount
    }
}
