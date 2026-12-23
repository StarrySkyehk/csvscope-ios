import Foundation
import SwiftUI
import Observation
import CSVScopeCore

public enum AppAppearanceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    public var iconName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }
}

public enum RowSpacingPreset: Double, CaseIterable, Identifiable, Sendable {
    case compact = 26
    case standard = 34
    case comfortable = 44
    case spacious = 58

    public var id: Double { rawValue }

    public var displayName: String {
        switch self {
        case .compact: return "紧凑"
        case .standard: return "标准"
        case .comfortable: return "舒适"
        case .spacious: return "宽松"
        }
    }
}

public struct RecentFileItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let fileSize: UInt64
    public let lastOpened: Date
    public let bookmarkData: Data
}

public struct SelectedCell: Identifiable, Equatable {
    public var id: String { "\(rawRowIndex)-\(columnIndex)" }
    public let displayRowIndex: UInt64
    public let rawRowIndex: UInt64
    public let columnIndex: Int
    public let columnName: String
    public let value: String
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

@MainActor
@Observable
public final class DocumentSession {
    public static let appGroupID = "group.com.starrysky.csvscope"
    private static let recentsKey = "csvscope.recentFiles.v1"
    private static let appearanceKey = "csvscope.appearanceMode.v1"
    private static let rowHeightKey = "csvscope.rowHeight.v1"
    private static let defaultColWidthKey = "csvscope.defaultColWidth.v1"

    // Appearance (Dark Mode toggle, Row Spacing & Column Widths)
    public var appearanceMode: AppAppearanceMode = .system {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: Self.appearanceKey)
            CrashReporter.shared.recordEvent("Appearance changed to \(appearanceMode.rawValue)")
        }
    }

    public var rowHeight: Double = RowSpacingPreset.standard.rawValue {
        didSet {
            let clamped = max(24, min(72, rowHeight))
            if clamped != rowHeight {
                rowHeight = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.rowHeightKey)
            gridRevision += 1
        }
    }

    public var defaultColumnWidth: Double = 148 {
        didSet {
            let clamped = max(64, min(400, defaultColumnWidth))
            if clamped != defaultColumnWidth {
                defaultColumnWidth = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.defaultColWidthKey)
            gridRevision += 1
        }
    }

    public private(set) var columnWidths: [Int: Double] = [:]
    public private(set) var columnWidthsRevision: Int = 0

    // Document state
    public private(set) var engine: CSVSessionEngine?
    public private(set) var descriptor: CSVDocumentDescriptor?
    public private(set) var recentFiles: [RecentFileItem] = []
    public private(set) var visibleRowCount: UInt64 = 0
    public private(set) var gridRevision: Int = 0

    // Indexing progress
    public private(set) var isIndexing = false
    public private(set) var indexProgress: Double = 0
    public private(set) var indexedRows: UInt64 = 0

    // Search state
    public var isSearchVisible = false
    public var searchQuery = SearchQuery(text: "")
    public private(set) var isSearching = false
    public private(set) var searchProgress: Double = 0
    public private(set) var searchMatchCount = 0
    public private(set) var currentMatchIndex: Int = -1
    public private(set) var searchErrorMessage: String?

    // Sort & Filter state
    public private(set) var activeSort: SortSpec?
    public private(set) var isSorting = false
    public private(set) var sortProgress: Double = 0
    public var filterConditions: [FilterCondition] = []
    public private(set) var isFiltering = false
    public private(set) var activeFilterCount = 0

    // Stats state
    public private(set) var selectedStatsColumn: Int?
    public private(set) var columnStatsCache: [Int: ColumnStats] = [:]
    public private(set) var isComputingStats = false
    public private(set) var statsProgress: Double = 0

    // UI sheets & navigation
    public var isShowingFileImporter = false
    public var isShowingFilterSheet = false
    public var isShowingStatsInspector = false
    public var isShowingJumpSheet = false
    public var isShowingSettings = false
    public var isShowingCrashLogs = false
    public var isShowingExportSheet = false
    public var exportedFileURL: URL?
    public var selectedCell: SelectedCell?
    public var pendingScrollToRow: UInt64?
    public var highlightedRawRow: UInt64?
    public var highlightedColumn: Int?
    public var errorMessage: String?

    // Advanced Edit Mode (disabled by default — read-only safety)
    public var isEditModeEnabled = false
    public private(set) var editCount = 0
    public private(set) var canUndo = false
    public private(set) var canRedo = false

    // Background cancellation tokens
    private var activeSecurityURL: URL?
    private var hasJumpedToFirstHit = false
    private var indexCancel: CancelFlag?
    private var searchCancel: CancelFlag?
    private var sortCancel: CancelFlag?
    private var filterCancel: CancelFlag?
    private var statsCancel: CancelFlag?

    public init() {
        if let raw = UserDefaults.standard.string(forKey: Self.appearanceKey),
           let saved = AppAppearanceMode(rawValue: raw) {
            self.appearanceMode = saved
        }
        let savedRowHeight = UserDefaults.standard.double(forKey: Self.rowHeightKey)
        if savedRowHeight >= 24 && savedRowHeight <= 72 {
            self.rowHeight = savedRowHeight
        }
        let savedColWidth = UserDefaults.standard.double(forKey: Self.defaultColWidthKey)
        if savedColWidth >= 64 && savedColWidth <= 400 {
            self.defaultColumnWidth = savedColWidth
        }
        loadRecents()
    }

    private func columnWidthsStorageKey(for docID: String) -> String {
        "csvscope.colWidths.\(docID)"
    }

    private func loadColumnWidths(for docID: String) {
        let key = columnWidthsStorageKey(for: docID)
        guard let data = UserDefaults.standard.data(forKey: key),
              let dict = try? JSONDecoder().decode([Int: Double].self, from: data) else {
            columnWidths = [:]
            columnWidthsRevision += 1
            return
        }
        columnWidths = dict
        columnWidthsRevision += 1
    }

    public func setColumnWidth(_ columnIndex: Int, width: Double) {
        let clamped = max(56, min(600, width))
        columnWidths[columnIndex] = clamped
        if let docID = descriptor?.id,
           let data = try? JSONEncoder().encode(columnWidths) {
            UserDefaults.standard.set(data, forKey: columnWidthsStorageKey(for: docID))
        }
        columnWidthsRevision += 1
    }

    public func resetColumnWidths() {
        columnWidths = [:]
        if let docID = descriptor?.id {
            UserDefaults.standard.removeObject(forKey: columnWidthsStorageKey(for: docID))
        }
        columnWidthsRevision += 1
        gridRevision += 1
    }

    public func toggleDarkMode() {
        switch appearanceMode {
        case .system, .light:
            appearanceMode = .dark
        case .dark:
            appearanceMode = .light
        }
    }

    public func presentFilePicker() {
        DocumentPickerPresenter.present(
            onPick: { [weak self] url in
                self?.openFile(url: url, isCopiedFromPicker: true)
            },
            onCancel: {},
            onError: { [weak self] message in
                self?.errorMessage = message
            }
        )
    }

    // MARK: - File Open & Lifecycle

    public func openFile(
        url: URL,
        encodingOverride: DetectedEncoding? = nil,
        delimiterOverride: CSVDelimiter? = nil,
        hasHeader: Bool? = nil,
        isCopiedFromPicker: Bool = false
    ) {
        let shouldStop = url.startAccessingSecurityScopedResource()
        CrashReporter.shared.recordEvent("Opening file: \(url.lastPathComponent) (securityScoped=\(shouldStop), copiedFromPicker=\(isCopiedFromPicker))")

        // Guard against accidentally picking a folder
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            if shouldStop { url.stopAccessingSecurityScopedResource() }
            self.errorMessage = "所选项目是文件夹，请选择具体的 CSV / TSV 文件。"
            return
        }

        // Move/clone picker Inbox copies to a stable local folder so Recent Files keeps working
        let workingURL: URL
        if isCopiedFromPicker || url.path.contains("-Inbox/") || url.path.contains("/tmp/") {
            workingURL = (try? Self.copyToStableInboxIfNeeded(from: url)) ?? url
        } else {
            workingURL = url
        }

        closeCurrentDocument()

        if shouldStop && workingURL == url {
            activeSecurityURL = url
        } else if shouldStop {
            url.stopAccessingSecurityScopedResource()
        }

        let useHeader = hasHeader ?? true
        do {
            let newEngine: CSVSessionEngine
            do {
                newEngine = try CSVSessionEngine(
                    url: workingURL,
                    encodingOverride: encodingOverride,
                    delimiterOverride: delimiterOverride,
                    hasHeader: useHeader
                )
            } catch {
                // Fallback for third-party File Providers (WeChat/QQ/OneDrive/iCloud) that block direct POSIX open()
                CrashReporter.shared.recordError("DirectOpenFallback", error: error)
                let localCopy = try Self.streamCopyViaCoordinator(from: workingURL)
                newEngine = try CSVSessionEngine(
                    url: localCopy,
                    encodingOverride: encodingOverride,
                    delimiterOverride: delimiterOverride,
                    hasHeader: useHeader
                )
            }
            self.engine = newEngine
            self.descriptor = newEngine.descriptor
            self.visibleRowCount = newEngine.visibleRowCount
            self.columnStatsCache = newEngine.loadCachedStats()
            self.loadColumnWidths(for: newEngine.descriptor.id)
            self.editCount = newEngine.editStore.editCount
            self.canUndo = newEngine.editStore.canUndo
            self.canRedo = newEngine.editStore.canRedo
            self.errorMessage = nil
            self.gridRevision += 1
            saveRecent(url: newEngine.fileURL, descriptor: newEngine.descriptor)
            CrashReporter.shared.recordEvent("Opened \(newEngine.descriptor.displayName): \(newEngine.descriptor.fileSize) bytes, enc=\(newEngine.descriptor.encoding.rawValue), delim=\(newEngine.descriptor.delimiter.shortName), previewRows=\(newEngine.visibleRowCount)")

            if newEngine.descriptor.isIndexComplete {
                self.isIndexing = false
                self.indexProgress = 1.0
                self.indexedRows = newEngine.descriptor.totalDataRows
            } else {
                startBackgroundIndexing(engine: newEngine)
            }
        } catch {
            CrashReporter.shared.recordError("openFile", error: error)
            if let sec = activeSecurityURL {
                sec.stopAccessingSecurityScopedResource()
                activeSecurityURL = nil
            }
            self.errorMessage = error.localizedDescription
        }
    }

    private static func copyToStableInboxIfNeeded(from sourceURL: URL) throws -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let inbox = base.appendingPathComponent("OpenedFiles", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)

        let dest = inbox.appendingPathComponent(sourceURL.lastPathComponent)
        if sourceURL.standardizedFileURL == dest.standardizedFileURL {
            return dest
        }
        if fm.fileExists(atPath: dest.path) {
            try? fm.removeItem(at: dest)
        }
        do {
            try fm.moveItem(at: sourceURL, to: dest)
        } catch {
            try fm.copyItem(at: sourceURL, to: dest)
        }
        return dest
    }

    private static func streamCopyViaCoordinator(from sourceURL: URL) throws -> URL {
        var coordinatorError: NSError?
        var resultURL: URL?
        var copyError: Error?

        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordinatorError) { coordinatedURL in
            do {
                let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("PickedInbox", isDirectory: true)
                try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
                let dest = inbox.appendingPathComponent(coordinatedURL.lastPathComponent)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try? FileManager.default.removeItem(at: dest)
                }
                let reader = try FileHandle(forReadingFrom: coordinatedURL)
                defer { try? reader.close() }
                FileManager.default.createFile(atPath: dest.path, contents: nil)
                let writer = try FileHandle(forWritingTo: dest)
                defer { try? writer.close() }

                let chunkSize = 64 * 1024
                while let data = try reader.read(upToCount: chunkSize), !data.isEmpty {
                    try writer.write(contentsOf: data)
                }
                resultURL = dest
            } catch {
                copyError = error
            }
        }

        if let coordinatorError { throw coordinatorError }
        if let copyError { throw copyError }
        guard let resultURL else {
            throw CSVScopeError.cannotOpenFile(sourceURL.lastPathComponent)
        }
        return resultURL
    }

    public func openRecent(_ item: RecentFileItem) {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: item.bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else {
            errorMessage = "无法恢复该文件的访问权限，请重新从「文件」App 打开。"
            return
        }
        openFile(url: url)
    }

    public func reloadWithSettings(encoding: DetectedEncoding, delimiter: CSVDelimiter, hasHeader: Bool) {
        guard let url = engine?.fileURL else { return }
        openFile(url: url, encodingOverride: encoding, delimiterOverride: delimiter, hasHeader: hasHeader)
    }

    public func closeCurrentDocument() {
        indexCancel?.cancel()
        searchCancel?.cancel()
        sortCancel?.cancel()
        filterCancel?.cancel()
        statsCancel?.cancel()

        engine?.close()
        engine = nil
        descriptor = nil
        visibleRowCount = 0
        isIndexing = false
        indexProgress = 0
        indexedRows = 0
        isSearching = false
        searchMatchCount = 0
        currentMatchIndex = -1
        searchErrorMessage = nil
        activeSort = nil
        isSorting = false
        filterConditions = []
        activeFilterCount = 0
        isFiltering = false
        selectedStatsColumn = nil
        columnStatsCache = [:]
        highlightedRawRow = nil
        highlightedColumn = nil
        isEditModeEnabled = false
        editCount = 0
        canUndo = false
        canRedo = false
        gridRevision += 1

        if let secURL = activeSecurityURL {
            secURL.stopAccessingSecurityScopedResource()
            activeSecurityURL = nil
        }
    }

    public func handleIncomingURL(_ url: URL) {
        if url.scheme == "csvscope" {
            // Check App Group inbox handoff from Share Extension
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let fileName = components.queryItems?.first(where: { $0.name == "file" })?.value,
               let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) {
                let target = container.appendingPathComponent("Inbox", isDirectory: true).appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: target.path) {
                    openFile(url: target)
                    return
                }
            }
            return
        }
        openFile(url: url)
    }

    public func openDemoDataset() {
        let dir = FileManager.default.temporaryDirectory
        let demoURL = dir.appendingPathComponent("CSVScope_Demo_10k.csv")
        if !FileManager.default.fileExists(atPath: demoURL.path) {
            var lines: [String] = ["id,订单号,城市,品类,金额,状态,备注"]
            lines.reserveCapacity(10_001)
            let cities = ["香港", "深圳", "上海", "北京", "广州", "杭州", "成都"]
            let categories = ["电子产品", "家居", "办公", "户外", "图书"]
            let statuses = ["已完成", "配送中", "待支付", "已退款"]
            for i in 1...10_000 {
                let city = cities[i % cities.count]
                let cat = categories[i % categories.count]
                let status = statuses[i % statuses.count]
                let amount = String(format: "%.2f", Double((i * 37) % 5000) + 0.50)
                let note = (i % 17 == 0) ? "\"含逗号, 示例备注 #\(i)\"" : "标准订单 #\(i)"
                lines.append("\(i),ORD-\(String(format: "%06d", i)),\(city),\(cat),\(amount),\(status),\(note)")
            }
            try? lines.joined(separator: "\n").data(using: .utf8)?.write(to: demoURL, options: .atomic)
        }
        CrashReporter.shared.recordEvent("Opening demo dataset: \(demoURL.lastPathComponent)")
        openFile(url: demoURL)
    }

    private func startBackgroundIndexing(engine: CSVSessionEngine) {
        let cancel = CancelFlag()
        indexCancel = cancel
        isIndexing = true
        indexProgress = 0
        indexedRows = 0

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let index = try engine.buildFullIndex(
                    isCancelled: { cancel.isCancelled },
                    onProgress: { rows, scanned, total in
                        let pct = total > 0 ? Double(scanned) / Double(total) : 1.0
                        Task { @MainActor [weak self] in
                            guard let self, self.indexCancel === cancel else { return }
                            self.indexedRows = rows
                            self.indexProgress = pct
                            if self.activeSort == nil && self.activeFilterCount == 0 {
                                self.visibleRowCount = rows
                            }
                        }
                    }
                )
                await MainActor.run { [weak self] in
                    guard let self, self.indexCancel === cancel else { return }
                    self.isIndexing = false
                    self.indexProgress = 1.0
                    self.indexedRows = index.totalRows
                    self.descriptor = engine.descriptor
                    self.visibleRowCount = engine.visibleRowCount
                    self.gridRevision += 1
                }
            } catch CSVScopeError.cancelled {
                // Ignored
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.indexCancel === cancel else { return }
                    self.isIndexing = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Search

    public func runSearch() {
        searchCancel?.cancel()
        searchErrorMessage = nil
        highlightedRawRow = nil
        highlightedColumn = nil
        currentMatchIndex = -1
        searchMatchCount = 0

        guard let engine, let rowIndex = engine.rowIndex else {
            if !searchQuery.text.isEmpty {
                searchErrorMessage = "正在构建索引，请稍候…"
            }
            return
        }
        let query = searchQuery
        guard !query.text.isEmpty else {
            engine.setSearchHits(nil)
            isSearching = false
            gridRevision += 1
            return
        }

        let cancel = CancelFlag()
        searchCancel = cancel
        isSearching = true
        searchProgress = 0
        let outputURL = engine.searchHitsURL
        let encoding = engine.descriptor.encoding
        let delimiter = engine.descriptor.delimiter
        self.hasJumpedToFirstHit = false

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let totalMatches = try ParallelSearchEngine.search(
                    query: query,
                    reader: engine.reader,
                    rowIndex: rowIndex,
                    encoding: encoding,
                    delimiter: delimiter,
                    outputURL: outputURL,
                    isCancelled: { cancel.isCancelled },
                    onProgress: { prog in
                        Task { @MainActor [weak self] in
                            guard let self, self.searchCancel === cancel else { return }
                            self.searchMatchCount = prog.matchCount
                            self.searchProgress = prog.totalRows > 0 ? Double(prog.scannedRows) / Double(prog.totalRows) : 1.0
                            if !self.hasJumpedToFirstHit, let first = prog.firstHit {
                                self.hasJumpedToFirstHit = true
                                self.currentMatchIndex = 0
                                self.jumpToRawHit(first)
                            }
                        }
                    }
                )
                let store = try SearchHitStore(fileURL: outputURL, count: totalMatches)
                await MainActor.run { [weak self] in
                    guard let self, self.searchCancel === cancel else {
                        store.close()
                        return
                    }
                    engine.setSearchHits(store)
                    self.searchMatchCount = totalMatches
                    self.searchProgress = 1.0
                    self.isSearching = false
                    if totalMatches > 0 && self.currentMatchIndex < 0 {
                        self.currentMatchIndex = 0
                        if let first = store.hit(at: 0) {
                            self.jumpToRawHit(first)
                        }
                    }
                    self.gridRevision += 1
                }
            } catch CSVScopeError.cancelled {
                // Ignored
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.searchCancel === cancel else { return }
                    self.isSearching = false
                    self.searchErrorMessage = error.localizedDescription
                }
            }
        }
    }

    public func nextMatch() {
        guard let store = engine?.searchHits, store.count > 0 else { return }
        let next = (currentMatchIndex + 1) % store.count
        currentMatchIndex = next
        if let hit = store.hit(at: next) {
            jumpToRawHit(hit)
        }
    }

    public func previousMatch() {
        guard let store = engine?.searchHits, store.count > 0 else { return }
        let prev = currentMatchIndex <= 0 ? store.count - 1 : currentMatchIndex - 1
        currentMatchIndex = prev
        if let hit = store.hit(at: prev) {
            jumpToRawHit(hit)
        }
    }

    public func clearSearch() {
        searchCancel?.cancel()
        searchQuery.text = ""
        searchMatchCount = 0
        currentMatchIndex = -1
        searchErrorMessage = nil
        isSearching = false
        highlightedRawRow = nil
        highlightedColumn = nil
        engine?.setSearchHits(nil)
        gridRevision += 1
    }

    private func jumpToRawHit(_ hit: SearchHit) {
        let rawRow = UInt64(hit.rawRowIndex)
        highlightedRawRow = rawRow
        highlightedColumn = hit.columnIndex == SearchHit.anyColumn ? nil : Int(hit.columnIndex)
        if let displayRow = engine?.displayRow(forRawRow: rawRow) {
            pendingScrollToRow = displayRow
        }
        gridRevision += 1
    }

    // MARK: - Filter

    public func applyFilters(_ conditions: [FilterCondition]) {
        filterCancel?.cancel()
        sortCancel?.cancel()
        isSorting = false
        filterConditions = conditions
        guard let engine, let rowIndex = engine.rowIndex else { return }

        let active = conditions.filter { !$0.op.requiresValue || !$0.value.isEmpty }
        guard !active.isEmpty else {
            engine.setFilterProjection(nil)
            activeFilterCount = 0
            activeSort = nil
            visibleRowCount = engine.visibleRowCount
            pendingScrollToRow = 0
            gridRevision += 1
            return
        }

        let cancel = CancelFlag()
        filterCancel = cancel
        isFiltering = true
        let outputURL = engine.filterIndexURL
        let encoding = engine.descriptor.encoding
        let delimiter = engine.descriptor.delimiter

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                _ = try FilterEngine.apply(
                    conditions: active,
                    reader: engine.reader,
                    rowIndex: rowIndex,
                    encoding: encoding,
                    delimiter: delimiter,
                    outputURL: outputURL,
                    isCancelled: { cancel.isCancelled }
                )
                let proj = try RowProjectionStore(fileURL: outputURL)
                await MainActor.run { [weak self] in
                    guard let self, self.filterCancel === cancel else {
                        proj.close()
                        return
                    }
                    engine.setFilterProjection(proj)
                    self.activeFilterCount = active.count
                    self.activeSort = nil
                    self.visibleRowCount = proj.count
                    self.isFiltering = false
                    self.pendingScrollToRow = 0
                    self.gridRevision += 1
                    CrashReporter.shared.recordEvent("Filter applied: \(active.count) condition(s), matched \(proj.count) rows")
                }
            } catch CSVScopeError.cancelled {
                // Ignored
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.filterCancel === cancel else { return }
                    self.isFiltering = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    public func clearFilters() {
        applyFilters([])
    }

    // MARK: - Sort

    public func sortByColumn(_ columnIndex: Int, ascending: Bool? = nil) {
        sortCancel?.cancel()
        guard let engine, let rowIndex = engine.rowIndex else { return }

        let targetAscending: Bool
        if let ascending {
            targetAscending = ascending
        } else if let current = activeSort, current.columnIndex == columnIndex {
            targetAscending = !current.ascending
        } else {
            targetAscending = true
        }

        let cancel = CancelFlag()
        sortCancel = cancel
        isSorting = true
        sortProgress = 0
        let outputURL = engine.sortIndexURL
        let encoding = engine.descriptor.encoding
        let delimiter = engine.descriptor.delimiter
        let sourceFilter = engine.filterProjection

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let inferred = try ExternalSortEngine.inferColumnType(
                    columnIndex: columnIndex,
                    reader: engine.reader,
                    rowIndex: rowIndex,
                    sourceProjection: sourceFilter,
                    encoding: encoding,
                    delimiter: delimiter
                )
                let spec = SortSpec(columnIndex: columnIndex, ascending: targetAscending, inferredType: inferred)
                try ExternalSortEngine.sort(
                    spec: spec,
                    reader: engine.reader,
                    rowIndex: rowIndex,
                    sourceProjection: sourceFilter,
                    encoding: encoding,
                    delimiter: delimiter,
                    outputURL: outputURL,
                    tempDirectory: FileManager.default.temporaryDirectory,
                    isCancelled: { cancel.isCancelled },
                    onProgress: { pct in
                        Task { @MainActor [weak self] in
                            guard let self, self.sortCancel === cancel else { return }
                            self.sortProgress = pct
                        }
                    }
                )
                let proj = try RowProjectionStore(fileURL: outputURL)
                await MainActor.run { [weak self] in
                    guard let self, self.sortCancel === cancel else {
                        proj.close()
                        return
                    }
                    engine.setSortProjection(proj)
                    self.activeSort = spec
                    self.visibleRowCount = proj.count
                    self.isSorting = false
                    self.sortProgress = 1.0
                    self.pendingScrollToRow = 0
                    self.gridRevision += 1
                }
            } catch CSVScopeError.cancelled {
                // Ignored
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.sortCancel === cancel else { return }
                    self.isSorting = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    public func clearSort() {
        sortCancel?.cancel()
        isSorting = false
        activeSort = nil
        engine?.setSortProjection(nil)
        visibleRowCount = engine?.visibleRowCount ?? 0
        gridRevision += 1
    }

    // MARK: - Column Stats

    public func inspectColumnStats(_ columnIndex: Int) {
        selectedStatsColumn = columnIndex
        isShowingStatsInspector = true

        if columnStatsCache[columnIndex] != nil {
            return
        }

        statsCancel?.cancel()
        guard let engine, let rowIndex = engine.rowIndex else { return }
        let cancel = CancelFlag()
        statsCancel = cancel
        isComputingStats = true
        statsProgress = 0
        let colName = columnIndex < engine.descriptor.headers.count ? engine.descriptor.headers[columnIndex] : "列 \(columnIndex + 1)"
        let encoding = engine.descriptor.encoding
        let delimiter = engine.descriptor.delimiter

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let stats = try ColumnStatsEngine.compute(
                    columnIndex: columnIndex,
                    columnName: colName,
                    reader: engine.reader,
                    rowIndex: rowIndex,
                    encoding: encoding,
                    delimiter: delimiter,
                    isCancelled: { cancel.isCancelled },
                    onProgress: { pct in
                        Task { @MainActor [weak self] in
                            guard let self, self.statsCancel === cancel else { return }
                            self.statsProgress = pct
                        }
                    }
                )
                await MainActor.run { [weak self] in
                    guard let self, self.statsCancel === cancel else { return }
                    self.columnStatsCache[columnIndex] = stats
                    engine.saveCachedStats(self.columnStatsCache)
                    self.isComputingStats = false
                    self.statsProgress = 1.0
                }
            } catch CSVScopeError.cancelled {
                // Ignored
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.statsCancel === cancel else { return }
                    self.isComputingStats = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Cell Detail & Advanced Edit Mode

    public func selectCell(displayRow: UInt64, columnIndex: Int) {
        guard let engine else { return }
        let rawRow = engine.rawRowIndex(forDisplayRow: displayRow)
        let value = engine.fullCellValue(rawRowIndex: rawRow, columnIndex: columnIndex)
        let colName = columnIndex < engine.descriptor.headers.count ? engine.descriptor.headers[columnIndex] : "列 \(columnIndex + 1)"
        selectedCell = SelectedCell(
            displayRowIndex: displayRow,
            rawRowIndex: rawRow,
            columnIndex: columnIndex,
            columnName: colName,
            value: value
        )
    }

    public func saveCellEdit(rawRow: UInt64, col: Int, oldValue: String, newValue: String) {
        guard let engine else { return }
        engine.editStore.updateCell(row: rawRow, col: col, oldValue: oldValue, newValue: newValue)
        engine.invalidateRowCache(rawRow: rawRow)
        editCount = engine.editStore.editCount
        canUndo = engine.editStore.canUndo
        canRedo = engine.editStore.canRedo
        gridRevision += 1
    }

    public func undoEdit() {
        guard let engine, engine.editStore.undo() else { return }
        editCount = engine.editStore.editCount
        canUndo = engine.editStore.canUndo
        canRedo = engine.editStore.canRedo
        gridRevision += 1
    }

    public func redoEdit() {
        guard let engine, engine.editStore.redo() else { return }
        editCount = engine.editStore.editCount
        canUndo = engine.editStore.canUndo
        canRedo = engine.editStore.canRedo
        gridRevision += 1
    }

    public func exportCurrentCSV() {
        guard let engine, let rowIndex = engine.rowIndex else { return }
        let outName = "Exported_\(engine.descriptor.displayName)"
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(outName)
        let desc = engine.descriptor
        let proj = engine.activeProjection
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try engine.editStore.exportMergedCSV(
                    to: outURL,
                    descriptor: desc,
                    reader: engine.reader,
                    rowIndex: rowIndex,
                    projection: proj
                )
                await MainActor.run { [weak self] in
                    self?.exportedFileURL = outURL
                    self?.isShowingExportSheet = true
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Recents

    private func loadRecents() {
        guard let data = UserDefaults.standard.data(forKey: Self.recentsKey),
              let items = try? JSONDecoder().decode([RecentFileItem].self, from: data) else {
            return
        }
        recentFiles = items
    }

    private func saveRecent(url: URL, descriptor: CSVDocumentDescriptor) {
        guard let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return
        }
        let item = RecentFileItem(
            id: descriptor.id,
            name: descriptor.displayName,
            fileSize: descriptor.fileSize,
            lastOpened: Date(),
            bookmarkData: bookmark
        )
        var list = recentFiles.filter { $0.id != item.id }
        list.insert(item, at: 0)
        recentFiles = Array(list.prefix(15))
        if let data = try? JSONEncoder().encode(recentFiles) {
            UserDefaults.standard.set(data, forKey: Self.recentsKey)
        }
    }

    public func clearRecents() {
        recentFiles = []
        UserDefaults.standard.removeObject(forKey: Self.recentsKey)
    }
}
