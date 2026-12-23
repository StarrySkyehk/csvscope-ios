import Foundation

/// Copy-on-Write edit overlay backed by an append-only WAL file (`edits.wal`).
/// Allows editing a 1M+ row CSV cleanly without rewriting the original file on every edit.
public final class DeltaEditStore: @unchecked Sendable {
    public let walURL: URL
    private let lock = NSLock()
    private var cellOverrides: [CellEditKey: String] = [:]
    private var deletedRows: Set<UInt64> = []
    private var appendedRows: [(id: UInt64, values: [String])] = []
    private var nextAppendID: UInt64 = 1
    private var undoStack: [EditOperation] = []
    private var redoStack: [EditOperation] = []

    public init(walURL: URL) {
        self.walURL = walURL
        loadExistingWAL()
    }

    public var editCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cellOverrides.count + deletedRows.count + appendedRows.count
    }

    public var canUndo: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !undoStack.isEmpty
    }

    public var canRedo: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !redoStack.isEmpty
    }

    public func isDeleted(row: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return deletedRows.contains(row)
    }

    public func overrideValue(row: UInt64, col: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return cellOverrides[CellEditKey(rawRowIndex: row, columnIndex: col)]
    }

    public func applyOverlay(to fields: inout [String], rawRowIndex: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !cellOverrides.isEmpty else { return }
        for (key, value) in cellOverrides where key.rawRowIndex == rawRowIndex {
            while fields.count <= key.columnIndex {
                fields.append("")
            }
            fields[key.columnIndex] = value
        }
    }

    public func updateCell(row: UInt64, col: Int, oldValue: String?, newValue: String) {
        let op = EditOperation.updateCell(row: row, col: col, oldValue: oldValue, newValue: newValue)
        lock.lock()
        applyUnlocked(op)
        undoStack.append(op)
        redoStack.removeAll()
        persistUnlocked(op)
        lock.unlock()
    }

    public func deleteRow(_ row: UInt64) {
        let op = EditOperation.deleteRow(row: row)
        lock.lock()
        applyUnlocked(op)
        undoStack.append(op)
        redoStack.removeAll()
        persistUnlocked(op)
        lock.unlock()
    }

    public func restoreRow(_ row: UInt64) {
        let op = EditOperation.restoreRow(row: row)
        lock.lock()
        applyUnlocked(op)
        undoStack.append(op)
        redoStack.removeAll()
        persistUnlocked(op)
        lock.unlock()
    }

    public func appendRow(values: [String]) {
        lock.lock()
        let id = nextAppendID
        nextAppendID += 1
        let op = EditOperation.appendRow(tempID: id, values: values)
        applyUnlocked(op)
        undoStack.append(op)
        redoStack.removeAll()
        persistUnlocked(op)
        lock.unlock()
    }

    @discardableResult
    public func undo() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let last = undoStack.popLast() else { return false }
        let inverse: EditOperation
        switch last {
        case .updateCell(let row, let col, let oldVal, let newVal):
            inverse = .updateCell(row: row, col: col, oldValue: newVal, newValue: oldVal ?? "")
            if let oldVal = oldVal {
                cellOverrides[CellEditKey(rawRowIndex: row, columnIndex: col)] = oldVal
            } else {
                cellOverrides.removeValue(forKey: CellEditKey(rawRowIndex: row, columnIndex: col))
            }
        case .deleteRow(let row):
            inverse = .restoreRow(row: row)
            deletedRows.remove(row)
        case .restoreRow(let row):
            inverse = .deleteRow(row: row)
            deletedRows.insert(row)
        case .appendRow(let id, _):
            inverse = last
            appendedRows.removeAll { $0.id == id }
        }
        redoStack.append(last)
        persistUnlocked(inverse)
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let op = redoStack.popLast() else { return false }
        applyUnlocked(op)
        undoStack.append(op)
        persistUnlocked(op)
        return true
    }

    public func clearAll() {
        lock.lock()
        cellOverrides.removeAll()
        deletedRows.removeAll()
        appendedRows.removeAll()
        undoStack.removeAll()
        redoStack.removeAll()
        try? FileManager.default.removeItem(at: walURL)
        lock.unlock()
    }

    /// Streams the original CSV merged with active edits (and optional row projection) into a new output file.
    /// Preserves encoding, delimiter, and line endings.
    public func exportMergedCSV(
        to outputURL: URL,
        descriptor: CSVDocumentDescriptor,
        reader: ChunkedFileReader,
        rowIndex: SparseRowIndex,
        projection: RowProjectionStore? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws {
        let fm = FileManager.default
        let tmpURL = outputURL.appendingPathExtension("exporttmp")
        if fm.fileExists(atPath: tmpURL.path) { try? fm.removeItem(at: tmpURL) }
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw CSVScopeError.writeFailed("无法创建导出文件")
        }

        let handle = try FileHandle(forWritingTo: tmpURL)
        defer { try? handle.close() }

        let targetEncoding = descriptor.encoding.stringEncoding
        if descriptor.encoding == .utf8BOM {
            try handle.write(contentsOf: Data([0xEF, 0xBB, 0xBF]))
        }

        var outBuffer = Data()
        outBuffer.reserveCapacity(64 * 1024)

        func emitLine(_ fields: [String]) throws {
            let line = CSVByteParser.formatRow(fields, delimiter: descriptor.delimiter, lineEnding: descriptor.lineEnding)
            let encoded = line.data(using: targetEncoding) ?? Data(line.utf8)
            outBuffer.append(encoded)
            if outBuffer.count >= 64 * 1024 {
                try handle.write(contentsOf: outBuffer)
                outBuffer.removeAll(keepingCapacity: true)
            }
        }

        if descriptor.hasHeader {
            try emitLine(descriptor.headers)
        }

        let totalCount = projection?.count ?? rowIndex.totalRows
        for i in 0..<totalCount {
            let rawRow = projection?.rawRowIndex(at: i) ?? i
            if isDeleted(row: rawRow) { continue }

            let range = try rowIndex.byteRange(for: rawRow)
            let rawData = try reader.readRange(range)
            var fields = CSVByteParser.parseRow(rawData, delimiter: descriptor.delimiter, encoding: descriptor.encoding)
            applyOverlay(to: &fields, rawRowIndex: rawRow)
            try emitLine(fields)

            if totalCount > 0 && i % 10_000 == 0 {
                onProgress?(Double(i) / Double(totalCount))
            }
        }

        lock.lock()
        let extraRows = appendedRows
        lock.unlock()
        for row in extraRows {
            try emitLine(row.values)
        }

        if !outBuffer.isEmpty {
            try handle.write(contentsOf: outBuffer)
        }
        try handle.synchronize()
        try handle.close()

        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        try fm.moveItem(at: tmpURL, to: outputURL)
        onProgress?(1.0)
    }

    private func applyUnlocked(_ op: EditOperation) {
        switch op {
        case .updateCell(let row, let col, _, let newValue):
            cellOverrides[CellEditKey(rawRowIndex: row, columnIndex: col)] = newValue
        case .deleteRow(let row):
            deletedRows.insert(row)
        case .restoreRow(let row):
            deletedRows.remove(row)
        case .appendRow(let id, let values):
            if !appendedRows.contains(where: { $0.id == id }) {
                appendedRows.append((id: id, values: values))
                nextAppendID = max(nextAppendID, id + 1)
            }
        }
    }

    private func loadExistingWAL() {
        guard let data = try? Data(contentsOf: walURL),
              let text = String(data: data, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        for line in text.split(whereSeparator: \.isNewline) {
            if let lineData = line.data(using: .utf8),
               let op = try? decoder.decode(EditOperation.self, from: lineData) {
                applyUnlocked(op)
            }
        }
    }

    private func persistUnlocked(_ op: EditOperation) {
        let fm = FileManager.default
        let dir = walURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        guard var line = try? JSONEncoder().encode(op) else { return }
        line.append(0x0A)
        if !fm.fileExists(atPath: walURL.path) {
            fm.createFile(atPath: walURL.path, contents: line)
            return
        }
        if let handle = try? FileHandle(forWritingTo: walURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        }
    }
}
