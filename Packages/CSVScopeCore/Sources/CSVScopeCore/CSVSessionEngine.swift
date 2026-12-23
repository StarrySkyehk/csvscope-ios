import Foundation

/// Tiny O(1) LRU cache for decoded display rows so scrolling stays buttery smooth without blowing RAM.
private final class LRURowCache: @unchecked Sendable {
    private let capacity: Int
    private var dict: [UInt64: [String]] = [:]
    private var order: [UInt64] = []
    private let lock = NSLock()

    init(capacity: Int = 512) {
        self.capacity = capacity
    }

    func get(_ row: UInt64) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        guard let val = dict[row] else { return nil }
        if let idx = order.firstIndex(of: row) {
            order.remove(at: idx)
            order.append(row)
        }
        return val
    }

    func set(_ row: UInt64, values: [String]) {
        lock.lock()
        defer { lock.unlock() }
        if dict[row] != nil {
            dict[row] = values
            if let idx = order.firstIndex(of: row) {
                order.remove(at: idx)
                order.append(row)
            }
            return
        }
        dict[row] = values
        order.append(row)
        if order.count > capacity {
            let evict = order.removeFirst()
            dict.removeValue(forKey: evict)
        }
    }

    func removeAll() {
        lock.lock()
        dict.removeAll()
        order.removeAll()
        lock.unlock()
    }

    func invalidate(_ row: UInt64) {
        lock.lock()
        dict.removeValue(forKey: row)
        if let idx = order.firstIndex(of: row) {
            order.remove(at: idx)
        }
        lock.unlock()
    }
}

/// High-level facade coordinating file reader, encoding/delimiter detection, `rows.idx`,
/// active view projections (filter/sort), search hit store, edit WAL overlay, and LRU row cache.
public final class CSVSessionEngine: @unchecked Sendable {
    public let fileURL: URL
    public let reader: ChunkedFileReader
    public private(set) var descriptor: CSVDocumentDescriptor
    public let cacheDirectory: URL
    public let editStore: DeltaEditStore

    private let stateLock = NSLock()
    private var _rowIndex: SparseRowIndex?
    private var _previewRows: [[String]] = []
    private var _filterProjection: RowProjectionStore?
    private var _sortProjection: RowProjectionStore?
    private var _searchHits: SearchHitStore?
    private let rowCache = LRURowCache(capacity: 512)

    public var rowIndex: SparseRowIndex? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _rowIndex
    }

    public var searchHits: SearchHitStore? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _searchHits
    }

    public var activeProjection: RowProjectionStore? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _sortProjection ?? _filterProjection
    }

    public var filterProjection: RowProjectionStore? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _filterProjection
    }

    public var rowsIndexURL: URL { cacheDirectory.appendingPathComponent("rows.idx") }
    public var manifestURL: URL { cacheDirectory.appendingPathComponent("manifest.json") }
    public var searchHitsURL: URL { cacheDirectory.appendingPathComponent("search_hits.idx") }
    public var filterIndexURL: URL { cacheDirectory.appendingPathComponent("filter.idx") }
    public var sortIndexURL: URL { cacheDirectory.appendingPathComponent("order.idx") }
    public var statsCacheURL: URL { cacheDirectory.appendingPathComponent("stats.json") }

    public var visibleRowCount: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        if let sort = _sortProjection { return sort.count }
        if let filter = _filterProjection { return filter.count }
        if let idx = _rowIndex { return idx.totalRows }
        return UInt64(_previewRows.count)
    }

    /// Opens a CSV file, immediately sniffs encoding/delimiter, and parses up to 200 preview rows (< 100 ms).
    public init(
        url: URL,
        encodingOverride: DetectedEncoding? = nil,
        delimiterOverride: CSVDelimiter? = nil,
        hasHeader: Bool = true
    ) throws {
        self.fileURL = url
        self.reader = try ChunkedFileReader(url: url)
        let fingerprint = try reader.computeFingerprint()
        self.cacheDirectory = CacheManager.cacheDirectory(for: fingerprint)
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        self.editStore = DeltaEditStore(walURL: CacheManager.walURL(for: fingerprint))

        let sample = try reader.read(offset: 0, length: 65_536)
        let encoding = encodingOverride ?? EncodingDetector.detect(sample: sample)
        let delimiter = delimiterOverride ?? DelimiterDetector.detect(sample: sample, encoding: encoding)
        let lineEnding = DelimiterDetector.detectLineEnding(sample: sample)

        let bomStart = UInt64(encoding.bomLength)
        let firstLineInfo = try SparseRowIndexer.firstRowEndOffset(reader: reader, startOffset: bomStart)
        let firstLineData = try reader.readRange(ByteRange(start: bomStart, end: firstLineInfo.rowEnd))
        let firstFields = CSVByteParser.parseRow(firstLineData, delimiter: delimiter, encoding: encoding)

        let headers: [String]
        let dataStartOffset: UInt64
        if hasHeader && !firstFields.isEmpty {
            headers = firstFields.enumerated().map { idx, val in
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "列 \(idx + 1)" : trimmed
            }
            dataStartOffset = firstLineInfo.nextStart
        } else {
            let count = max(1, firstFields.count)
            headers = (0..<count).map { "列 \($0 + 1)" }
            dataStartOffset = bomStart
        }

        // Parse up to 200 preview rows synchronously for instant first frame
        var preview: [[String]] = []
        preview.reserveCapacity(200)
        var maxCols = headers.count
        var offset = dataStartOffset
        while preview.count < 200 && offset < reader.fileSize {
            let info = try SparseRowIndexer.firstRowEndOffset(reader: reader, startOffset: offset)
            let rowData = try reader.readRange(ByteRange(start: offset, end: info.rowEnd))
            let fields = CSVByteParser.parseRow(rowData, delimiter: delimiter, encoding: encoding, maxDisplayCharsPerField: 512)
            maxCols = max(maxCols, fields.count)
            preview.append(fields)
            if info.nextStart <= offset { break }
            offset = info.nextStart
        }

        var normalizedHeaders = headers
        while normalizedHeaders.count < maxCols {
            normalizedHeaders.append("列 \(normalizedHeaders.count + 1)")
        }

        self._previewRows = preview
        self.descriptor = CSVDocumentDescriptor(
            id: fingerprint,
            displayName: url.lastPathComponent,
            fileSize: reader.fileSize,
            encoding: encoding,
            delimiter: delimiter,
            hasHeader: hasHeader,
            lineEnding: lineEnding,
            headers: normalizedHeaders,
            columnCount: maxCols,
            totalDataRows: UInt64(preview.count),
            isIndexComplete: false
        )

        // Reuse valid cached `rows.idx` immediately if available and settings match
        if let cachedManifestData = try? Data(contentsOf: manifestURL),
           let cached = try? JSONDecoder().decode(CSVDocumentDescriptor.self, from: cachedManifestData),
           cached.id == fingerprint,
           cached.encoding == encoding,
           cached.delimiter == delimiter,
           cached.hasHeader == hasHeader,
           cached.isIndexComplete,
           let existingIndex = try? SparseRowIndex(fileURL: rowsIndexURL) {
            self._rowIndex = existingIndex
            self.descriptor.totalDataRows = existingIndex.totalRows
            self.descriptor.isIndexComplete = true
        }
    }

    public var dataStartOffset: UInt64 {
        let bomStart = UInt64(descriptor.encoding.bomLength)
        if !descriptor.hasHeader { return bomStart }
        return (try? SparseRowIndexer.firstRowEndOffset(reader: reader, startOffset: bomStart).nextStart) ?? bomStart
    }

    /// Builds `rows.idx` in the background and persists `manifest.json`.
    public func buildFullIndex(
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (UInt64, UInt64, UInt64) -> Void)? = nil
    ) throws -> SparseRowIndex {
        let start = dataStartOffset
        let result = try SparseRowIndexer.buildIndex(
            reader: reader,
            startOffset: start,
            outputURL: rowsIndexURL,
            isCancelled: isCancelled,
            onProgress: onProgress
        )
        let index = try SparseRowIndex(fileURL: result.indexURL)

        stateLock.lock()
        self._rowIndex = index
        self.descriptor.totalDataRows = result.totalRows
        self.descriptor.isIndexComplete = true
        stateLock.unlock()

        if let data = try? JSONEncoder().encode(descriptor) {
            try? data.write(to: manifestURL, options: .atomic)
        }
        CacheManager.evictIfNeeded()
        return index
    }

    /// Maps a display row index (respecting active sort/filter) to the underlying raw row index.
    public func rawRowIndex(forDisplayRow displayRow: UInt64) -> UInt64 {
        if let proj = activeProjection, let mapped = proj.rawRowIndex(at: displayRow) {
            return mapped
        }
        return displayRow
    }

    /// Fetches a display row with LRU caching and edit overlay applied.
    public func row(atDisplayIndex displayIndex: UInt64, maxDisplayChars: Int? = 512) -> [String] {
        let rawIdx = rawRowIndex(forDisplayRow: displayIndex)
        if let cached = rowCache.get(rawIdx) {
            var copy = cached
            editStore.applyOverlay(to: &copy, rawRowIndex: rawIdx)
            return copy
        }

        let fields: [String]
        if let index = rowIndex, rawIdx < index.totalRows {
            if let range = try? index.byteRange(for: rawIdx),
               let data = try? reader.readRange(range) {
                fields = CSVByteParser.parseRow(
                    data,
                    delimiter: descriptor.delimiter,
                    encoding: descriptor.encoding,
                    maxDisplayCharsPerField: maxDisplayChars
                )
            } else {
                fields = []
            }
        } else {
            stateLock.lock()
            fields = Int(rawIdx) < _previewRows.count ? _previewRows[Int(rawIdx)] : []
            stateLock.unlock()
        }

        if maxDisplayChars != nil {
            rowCache.set(rawIdx, values: fields)
        }
        var mutable = fields
        editStore.applyOverlay(to: &mutable, rawRowIndex: rawIdx)
        return mutable
    }

    /// Reads the full, untruncated text of a single cell (for detail inspection & editing).
    public func fullCellValue(rawRowIndex: UInt64, columnIndex: Int) -> String {
        if let edited = editStore.overrideValue(row: rawRowIndex, col: columnIndex) {
            return edited
        }
        guard let index = rowIndex, rawRowIndex < index.totalRows,
              let range = try? index.byteRange(for: rawRowIndex),
              let data = try? reader.readRange(range) else {
            stateLock.lock()
            defer { stateLock.unlock() }
            if Int(rawRowIndex) < _previewRows.count && columnIndex < _previewRows[Int(rawRowIndex)].count {
                return _previewRows[Int(rawRowIndex)][columnIndex]
            }
            return ""
        }
        return CSVByteParser.extractField(
            at: columnIndex,
            in: data,
            delimiter: descriptor.delimiter,
            encoding: descriptor.encoding
        ) ?? ""
    }

    public func invalidateRowCache(rawRow: UInt64) {
        rowCache.invalidate(rawRow)
    }

    public func setFilterProjection(_ projection: RowProjectionStore?) {
        stateLock.lock()
        _filterProjection?.close()
        _filterProjection = projection
        _sortProjection?.close()
        _sortProjection = nil
        stateLock.unlock()
    }

    public func setSortProjection(_ projection: RowProjectionStore?) {
        stateLock.lock()
        _sortProjection?.close()
        _sortProjection = projection
        stateLock.unlock()
    }

    public func setSearchHits(_ store: SearchHitStore?) {
        stateLock.lock()
        _searchHits?.close()
        _searchHits = store
        stateLock.unlock()
    }

    /// Finds the current display row index corresponding to a raw row index.
    public func displayRow(forRawRow targetRaw: UInt64) -> UInt64? {
        guard let proj = activeProjection else {
            return targetRaw < visibleRowCount ? targetRaw : nil
        }
        // Scan projection linearly (compact disk read; acceptable for jump on click)
        for d in 0..<proj.count {
            if proj.rawRowIndex(at: d) == targetRaw {
                return d
            }
        }
        return nil
    }

    public func loadCachedStats() -> [Int: ColumnStats] {
        guard let data = try? Data(contentsOf: statsCacheURL),
              let dict = try? JSONDecoder().decode([Int: ColumnStats].self, from: data) else {
            return [:]
        }
        return dict
    }

    public func saveCachedStats(_ stats: [Int: ColumnStats]) {
        if let data = try? JSONEncoder().encode(stats) {
            try? data.write(to: statsCacheURL, options: .atomic)
        }
    }

    public func close() {
        stateLock.lock()
        _rowIndex?.close()
        _rowIndex = nil
        _filterProjection?.close()
        _filterProjection = nil
        _sortProjection?.close()
        _sortProjection = nil
        _searchHits?.close()
        _searchHits = nil
        stateLock.unlock()
        reader.close()
        rowCache.removeAll()
    }
}
