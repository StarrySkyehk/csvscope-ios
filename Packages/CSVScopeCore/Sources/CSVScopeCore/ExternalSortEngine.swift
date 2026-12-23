import Foundation

/// Bounded-memory External Merge Sort producing a sorted `order.idx` (`UInt32[]` row indices).
/// Peak RAM remains well under ~32 MB even for multi-million-row CSV files.
public enum ExternalSortEngine {
    public static let defaultRunRowLimit = 50_000

    private enum SortKey: Equatable {
        case empty
        case number(Double)
        case text(String)
    }

    private struct RunEntry {
        let key: SortKey
        let rowIndex: UInt32
    }

    /// Strict weak ordering comparator:
    /// - Empty values ALWAYS stay at the bottom (`NULLS LAST`) for both ascending AND descending sorts.
    /// - Non-finite doubles are prevented at key creation time so comparison is always transitive.
    private static func comesBefore(_ lhs: RunEntry, _ rhs: RunEntry, ascending: Bool) -> Bool {
        switch (lhs.key, rhs.key) {
        case (.empty, .empty):
            return lhs.rowIndex < rhs.rowIndex
        case (.empty, _):
            return false
        case (_, .empty):
            return true
        case (.number(let a), .number(let b)):
            if a == b { return lhs.rowIndex < rhs.rowIndex }
            return ascending ? (a < b) : (a > b)
        case (.text(let a), .text(let b)):
            if a == b { return lhs.rowIndex < rhs.rowIndex }
            return ascending ? (a < b) : (a > b)
        case (.number, .text):
            return ascending
        case (.text, .number):
            return !ascending
        }
    }

    /// Infers column type from up to 256 sampled non-empty values.
    public static func inferColumnType(
        columnIndex: Int,
        reader: ChunkedFileReader,
        rowIndex: SparseRowIndex,
        sourceProjection: RowProjectionStore? = nil,
        encoding: DetectedEncoding,
        delimiter: CSVDelimiter
    ) throws -> ColumnDataType {
        let available = sourceProjection?.count ?? rowIndex.totalRows
        let sampleLimit = min(available, 256)
        guard sampleLimit > 0 else { return .text }

        var nonEmpty = 0
        var numericCount = 0
        var boolCount = 0

        for idx in 0..<sampleLimit {
            let rawRow: UInt64
            if let proj = sourceProjection {
                guard let mapped = proj.rawRowIndex(at: idx) else { continue }
                rawRow = mapped
            } else {
                rawRow = idx
            }
            let range = try rowIndex.byteRange(for: rawRow)
            let data = try reader.readRange(range)
            guard let field = CSVByteParser.extractField(at: columnIndex, in: data, delimiter: delimiter, encoding: encoding) else {
                continue
            }
            let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            nonEmpty += 1
            if let n = Double(trimmed), n.isFinite {
                numericCount += 1
            }
            let low = trimmed.lowercased()
            if low == "true" || low == "false" {
                boolCount += 1
            }
        }

        guard nonEmpty > 0 else { return .text }
        if Double(numericCount) / Double(nonEmpty) >= 0.85 {
            return .number
        }
        if Double(boolCount) / Double(nonEmpty) >= 0.90 {
            return .boolean
        }
        return .text
    }

    /// Sorts either the full dataset or an active filter projection into `outputURL` (`order.idx`).
    public static func sort(
        spec: SortSpec,
        reader: ChunkedFileReader,
        rowIndex: SparseRowIndex,
        sourceProjection: RowProjectionStore?,
        encoding: DetectedEncoding,
        delimiter: CSVDelimiter,
        outputURL: URL,
        tempDirectory: URL,
        runRowLimit: Int = defaultRunRowLimit,
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws {
        let totalCount = sourceProjection?.count ?? rowIndex.totalRows
        guard totalCount > 0 else {
            try RowProjectionStore.write(rowIndices: [], to: outputURL)
            onProgress?(1.0)
            return
        }

        let effectiveRunLimit = max(2, runRowLimit)
        let fm = FileManager.default
        let runDir = tempDirectory.appendingPathComponent("sort-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: runDir) }

        // Phase 1: Generate sorted runs on disk
        var runURLs: [URL] = []
        var currentRun: [RunEntry] = []
        currentRun.reserveCapacity(min(Int(totalCount), effectiveRunLimit))

        func flushRun() throws {
            guard !currentRun.isEmpty else { return }
            currentRun.sort { comesBefore($0, $1, ascending: spec.ascending) }
            let runURL = runDir.appendingPathComponent("run_\(runURLs.count).bin")
            try writeRun(currentRun, to: runURL)
            runURLs.append(runURL)
            currentRun.removeAll(keepingCapacity: true)
        }

        for displayIdx in 0..<totalCount {
            if displayIdx % 4096 == 0 && isCancelled() {
                throw CSVScopeError.cancelled
            }
            let rawRow: UInt64
            if let proj = sourceProjection {
                guard let mapped = proj.rawRowIndex(at: displayIdx) else { continue }
                rawRow = mapped
            } else {
                rawRow = displayIdx
            }
            guard rawRow < rowIndex.totalRows, rawRow <= UInt64(UInt32.max) else { continue }
            let range = try rowIndex.byteRange(for: rawRow)
            let data = try reader.readRange(range)
            let rawValue = CSVByteParser.extractField(at: spec.columnIndex, in: data, delimiter: delimiter, encoding: encoding) ?? ""
            let key = makeSortKey(rawValue, type: spec.inferredType)
            currentRun.append(RunEntry(key: key, rowIndex: UInt32(rawRow)))

            if currentRun.count >= effectiveRunLimit {
                try flushRun()
                onProgress?(0.5 * Double(displayIdx + 1) / Double(totalCount))
            }
        }
        try flushRun()

        guard !runURLs.isEmpty else {
            try RowProjectionStore.write(rowIndices: [], to: outputURL)
            onProgress?(1.0)
            return
        }

        // Fast path: single sorted run fits in memory — write directly
        if runURLs.count == 1 {
            let entries = try readRun(from: runURLs[0])
            try RowProjectionStore.write(rowIndices: entries.map(\.rowIndex), to: outputURL)
            onProgress?(1.0)
            return
        }

        // Phase 2: K-way merge across sorted runs
        var readers = try runURLs.map { try RunStreamReader(url: $0) }
        defer { readers.forEach { $0.close() } }

        struct HeapNode {
            let entry: RunEntry
            let streamIndex: Int
        }

        var heap: [HeapNode] = []
        heap.reserveCapacity(readers.count)
        for (idx, stream) in readers.enumerated() {
            if let first = try stream.next() {
                heap.append(HeapNode(entry: first, streamIndex: idx))
            }
        }

        func siftDown(_ i: Int) {
            var parent = i
            while true {
                let left = parent * 2 + 1
                let right = left + 1
                var best = parent
                if left < heap.count && comesBefore(heap[left].entry, heap[best].entry, ascending: spec.ascending) { best = left }
                if right < heap.count && comesBefore(heap[right].entry, heap[best].entry, ascending: spec.ascending) { best = right }
                if best == parent { break }
                heap.swapAt(parent, best)
                parent = best
            }
        }
        if heap.count > 1 {
            for i in stride(from: heap.count / 2 - 1, through: 0, by: -1) {
                siftDown(i)
            }
        }

        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmpOut = outputURL.appendingPathExtension("tmp")
        if fm.fileExists(atPath: tmpOut.path) { try? fm.removeItem(at: tmpOut) }
        guard fm.createFile(atPath: tmpOut.path, contents: nil) else {
            throw CSVScopeError.writeFailed("无法创建排序索引文件")
        }
        let outHandle = try FileHandle(forWritingTo: tmpOut)
        defer { try? outHandle.close() }

        // Write placeholder header; update with exact mergedCount at end
        try outHandle.write(contentsOf: Data(count: RowProjectionStore.headerSize))

        var writeBuf = Data()
        writeBuf.reserveCapacity(4 * 4096)
        var mergedCount: UInt64 = 0

        while !heap.isEmpty {
            if mergedCount % 4096 == 0 && isCancelled() {
                throw CSVScopeError.cancelled
            }
            let smallest = heap[0]
            var rowLE = smallest.entry.rowIndex.littleEndian
            withUnsafeBytes(of: &rowLE) { writeBuf.append(contentsOf: $0) }
            mergedCount += 1

            if writeBuf.count >= 4 * 4096 {
                try outHandle.write(contentsOf: writeBuf)
                writeBuf.removeAll(keepingCapacity: true)
                onProgress?(0.5 + 0.5 * Double(mergedCount) / Double(totalCount))
            }

            if let replacement = try readers[smallest.streamIndex].next() {
                heap[0] = HeapNode(entry: replacement, streamIndex: smallest.streamIndex)
                siftDown(0)
            } else {
                let last = heap.removeLast()
                if !heap.isEmpty {
                    heap[0] = last
                    siftDown(0)
                }
            }
        }

        if !writeBuf.isEmpty {
            try outHandle.write(contentsOf: writeBuf)
        }

        var header = Data(capacity: RowProjectionStore.headerSize)
        header.append(contentsOf: RowProjectionStore.magic)
        var verLE = UInt32(1).littleEndian
        var countLE = mergedCount.littleEndian
        withUnsafeBytes(of: &verLE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &countLE) { header.append(contentsOf: $0) }
        try outHandle.seek(toOffset: 0)
        try outHandle.write(contentsOf: header)
        try outHandle.synchronize()
        try outHandle.close()

        if fm.fileExists(atPath: outputURL.path) { try fm.removeItem(at: outputURL) }
        try fm.moveItem(at: tmpOut, to: outputURL)
        onProgress?(1.0)
    }

    private static func makeSortKey(_ value: String, type: ColumnDataType) -> SortKey {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        if type == .number, let num = Double(trimmed), num.isFinite {
            return .number(num)
        }
        // Truncate overly long text sort keys to keep memory bounded per run
        if trimmed.count > 128 {
            return .text(String(trimmed.prefix(128)).lowercased())
        }
        return .text(trimmed.lowercased())
    }

    private static func writeRun(_ entries: [RunEntry], to url: URL) throws {
        var data = Data()
        data.reserveCapacity(entries.count * 16)
        for e in entries {
            var rowLE = e.rowIndex.littleEndian
            withUnsafeBytes(of: &rowLE) { data.append(contentsOf: $0) }
            switch e.key {
            case .empty:
                data.append(0)
            case .number(let n):
                data.append(1)
                var bits = n.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            case .text(let s):
                data.append(2)
                let utf8 = Data(s.utf8)
                var lenLE = UInt32(utf8.count).littleEndian
                withUnsafeBytes(of: &lenLE) { data.append(contentsOf: $0) }
                data.append(utf8)
            }
        }
        try data.write(to: url, options: .atomic)
    }

    private static func readRun(from url: URL) throws -> [RunEntry] {
        let reader = try RunStreamReader(url: url)
        defer { reader.close() }
        var result: [RunEntry] = []
        while let e = try reader.next() {
            result.append(e)
        }
        return result
    }

    private final class RunStreamReader {
        private let handle: FileHandle

        init(url: URL) throws {
            self.handle = try FileHandle(forReadingFrom: url)
        }

        func close() {
            try? handle.close()
        }

        func next() throws -> RunEntry? {
            guard let prefix = try handle.read(upToCount: 5), prefix.count == 5 else {
                return nil
            }
            let row = prefix.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
            let tag = prefix[4]
            switch tag {
            case 0:
                return RunEntry(key: .empty, rowIndex: row)
            case 1:
                guard let numData = try handle.read(upToCount: 8), numData.count == 8 else { return nil }
                let bits = numData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self).littleEndian }
                return RunEntry(key: .number(Double(bitPattern: bits)), rowIndex: row)
            case 2:
                guard let lenData = try handle.read(upToCount: 4), lenData.count == 4 else { return nil }
                let len = Int(lenData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian })
                guard len >= 0 else { return nil }
                if len == 0 {
                    return RunEntry(key: .text(""), rowIndex: row)
                }
                guard let textData = try handle.read(upToCount: len), textData.count == len else { return nil }
                return RunEntry(key: .text(String(decoding: textData, as: UTF8.self)), rowIndex: row)
            default:
                return nil
            }
        }
    }
}
