import SwiftUI
import UIKit
import CSVScopeCore

/// High-performance 2D virtualized CSV grid backed by a custom UIKit `UIScrollView`.
///
/// Key capabilities:
/// - Only instantiates visible cells + small overscan buffer (~60–120 lightweight views)
/// - Frozen header row and frozen row-number gutter synchronized with zero lag
/// - Virtual scroll coordinate mapping when logical height exceeds 8,000,000 pt
/// - Dynamic row height (24–72 pt) preserving the currently viewed row
/// - Excel-style direct interactive column width dragging on every column header border,
///   with live vertical guide line, width indicator pill, haptics, and double-tap auto-fit
/// - Dynamic semantic colors for Dark Mode & high-contrast search match highlighting
struct VirtualizedGridView: UIViewRepresentable {
    var session: DocumentSession
    var engine: CSVSessionEngine?
    var headers: [String]
    var totalRows: UInt64
    var revision: Int
    var activeSort: SortSpec?
    var highlightedRawRow: UInt64?
    var highlightedColumn: Int?
    var searchHighlightText: String
    var searchCaseSensitive: Bool
    var rowHeight: CGFloat
    var defaultColumnWidth: CGFloat
    var customColumnWidths: [Int: Double]
    var columnWidthsRevision: Int
    var onColumnWidthChanged: (Int, Double) -> Void
    var scrollToRow: UInt64?
    var onScrolledToRow: () -> Void
    var onCellTap: (UInt64, Int) -> Void
    var onColumnHeaderTap: (Int) -> Void

    func makeUIView(context: Context) -> CSVGridContainerView {
        let view = CSVGridContainerView()
        view.onCellTap = onCellTap
        view.onColumnHeaderTap = onColumnHeaderTap
        view.onColumnWidthChanged = onColumnWidthChanged
        return view
    }

    func updateUIView(_ uiView: CSVGridContainerView, context: Context) {
        uiView.onCellTap = onCellTap
        uiView.onColumnHeaderTap = onColumnHeaderTap
        uiView.onColumnWidthChanged = onColumnWidthChanged
        uiView.configure(
            engine: engine,
            headers: headers,
            totalRows: totalRows,
            revision: revision,
            activeSort: activeSort,
            highlightedRawRow: highlightedRawRow,
            highlightedColumn: highlightedColumn,
            searchHighlightText: searchHighlightText,
            searchCaseSensitive: searchCaseSensitive,
            rowHeight: rowHeight,
            defaultColumnWidth: defaultColumnWidth,
            customColumnWidths: customColumnWidths,
            columnWidthsRevision: columnWidthsRevision
        )
        if let target = scrollToRow {
            uiView.scrollToLogicalRow(target)
            DispatchQueue.main.async {
                onScrolledToRow()
            }
        }
    }
}

final class CSVGridContainerView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onCellTap: ((UInt64, Int) -> Void)?
    var onColumnHeaderTap: ((Int) -> Void)?
    var onColumnWidthChanged: ((Int, Double) -> Void)?

    private let headerHeight: CGFloat = 42
    private var rowHeight: CGFloat = 34
    private let rowGutterWidth: CGFloat = 68
    private var defaultColWidth: CGFloat = 148
    private let minColWidth: CGFloat = 56
    private let maxColWidth: CGFloat = 600
    private let maxPhysicalScrollHeight: CGFloat = 8_000_000

    private let scrollView = UIScrollView()
    private let contentHost = UIView()
    private let cornerView = UILabel()
    private let headerClipView = UIView()
    private let headerContentView = UIView()
    private let gutterClipView = UIView()
    private let gutterContentView = UIView()
    private let scrubberPill = UILabel()
    private let resizeGuideLine = UIView()
    private let resizeWidthPill = UILabel()

    private var engine: CSVSessionEngine?
    private var headers: [String] = []
    private var totalRows: UInt64 = 0
    private var lastRevision: Int = -1
    private var lastColWidthsRevision: Int = -1
    private var activeSort: SortSpec?
    private var highlightedRawRow: UInt64?
    private var highlightedColumn: Int?
    private var searchHighlightText = ""
    private var searchCaseSensitive = false

    // Per-column widths & precomputed prefix sums: columnOffsets[c] = left X of column c
    private var columnWidths: [CGFloat] = []
    private var columnOffsets: [CGFloat] = [0]
    private var activeResizeColumn: Int?
    private var resizeStartWidth: CGFloat = 0
    private var hitLimitHapticFired = false
    private let hapticGenerator = UIImpactFeedbackGenerator(style: .light)

    private var cellPool: [String: GridCellButton] = [:]
    private var headerButtons: [Int: UIButton] = [:]
    private var resizeHandles: [Int: ColumnResizeHandle] = [:]
    private var gutterLabels: [UInt64: UILabel] = [:]
    private var hidePillWorkItem: DispatchWorkItem?

    private var totalLogicalHeight: CGFloat {
        CGFloat(totalRows) * rowHeight
    }

    private var scrollScale: CGFloat {
        let logical = totalLogicalHeight
        guard logical > maxPhysicalScrollHeight, maxPhysicalScrollHeight > 0 else { return 1.0 }
        return logical / maxPhysicalScrollHeight
    }

    private var physicalContentHeight: CGFloat {
        min(totalLogicalHeight, maxPhysicalScrollHeight)
    }

    private var totalContentWidth: CGFloat {
        max(defaultColWidth, columnOffsets.last ?? defaultColWidth)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupHierarchy()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupHierarchy() {
        backgroundColor = .systemBackground

        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.alwaysBounceHorizontal = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.backgroundColor = .systemBackground
        addSubview(scrollView)
        scrollView.addSubview(contentHost)

        headerClipView.clipsToBounds = true
        headerClipView.backgroundColor = .secondarySystemBackground
        addSubview(headerClipView)
        headerClipView.addSubview(headerContentView)

        gutterClipView.clipsToBounds = true
        gutterClipView.backgroundColor = .secondarySystemBackground
        addSubview(gutterClipView)
        gutterClipView.addSubview(gutterContentView)

        cornerView.text = "#"
        cornerView.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        cornerView.textColor = .secondaryLabel
        cornerView.textAlignment = .center
        cornerView.backgroundColor = .secondarySystemBackground
        cornerView.layer.borderColor = UIColor.separator.cgColor
        cornerView.layer.borderWidth = 0.5
        addSubview(cornerView)

        resizeGuideLine.backgroundColor = .tintColor
        resizeGuideLine.isHidden = true
        resizeGuideLine.isUserInteractionEnabled = false
        addSubview(resizeGuideLine)

        resizeWidthPill.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        resizeWidthPill.textColor = .white
        resizeWidthPill.backgroundColor = .tintColor
        resizeWidthPill.textAlignment = .center
        resizeWidthPill.layer.cornerRadius = 11
        resizeWidthPill.layer.masksToBounds = true
        resizeWidthPill.alpha = 0
        resizeWidthPill.isUserInteractionEnabled = false
        addSubview(resizeWidthPill)

        scrubberPill.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        scrubberPill.textColor = .systemBackground
        scrubberPill.backgroundColor = UIColor.label.withAlphaComponent(0.78)
        scrubberPill.textAlignment = .center
        scrubberPill.layer.cornerRadius = 12
        scrubberPill.layer.masksToBounds = true
        scrubberPill.alpha = 0
        addSubview(scrubberPill)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.refreshDynamicColors()
        }
    }

    private func refreshDynamicColors() {
        let sep = UIColor.separator.cgColor
        cornerView.layer.borderColor = sep
        for btn in headerButtons.values {
            btn.layer.borderColor = sep
        }
        for label in gutterLabels.values {
            label.layer.borderColor = sep
        }
        for cell in cellPool.values {
            cell.layer.borderColor = sep
        }
        for handle in resizeHandles.values {
            handle.refreshAppearance(isDragging: handle.columnIndex == activeResizeColumn)
        }
        scrubberPill.backgroundColor = UIColor.label.withAlphaComponent(0.78)
        scrubberPill.textColor = .systemBackground
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height

        cornerView.frame = CGRect(x: 0, y: 0, width: rowGutterWidth, height: headerHeight)
        headerClipView.frame = CGRect(x: rowGutterWidth, y: 0, width: max(0, w - rowGutterWidth), height: headerHeight)
        gutterClipView.frame = CGRect(x: 0, y: headerHeight, width: rowGutterWidth, height: max(0, h - headerHeight))
        scrollView.frame = CGRect(x: rowGutterWidth, y: headerHeight, width: max(0, w - rowGutterWidth), height: max(0, h - headerHeight))

        updateContentSize()
        renderVisibleArea()
    }

    func configure(
        engine: CSVSessionEngine?,
        headers: [String],
        totalRows: UInt64,
        revision: Int,
        activeSort: SortSpec?,
        highlightedRawRow: UInt64?,
        highlightedColumn: Int?,
        searchHighlightText: String,
        searchCaseSensitive: Bool,
        rowHeight: CGFloat,
        defaultColumnWidth: CGFloat,
        customColumnWidths: [Int: Double],
        columnWidthsRevision: Int
    ) {
        let clampedHeight = max(24, min(72, rowHeight))
        let clampedDefaultColW = max(minColWidth, min(maxColWidth, defaultColumnWidth))
        let heightChanged = abs(self.rowHeight - clampedHeight) > 0.25
        let defaultWidthChanged = abs(self.defaultColWidth - clampedDefaultColW) > 0.25
        let headersChanged = self.headers != headers
        let colWidthsChanged = headersChanged || defaultWidthChanged || (self.lastColWidthsRevision != columnWidthsRevision)

        var anchorRow: UInt64?
        if heightChanged && self.totalRows > 0 {
            let oldScale = scrollScale.isFinite && scrollScale > 0 ? scrollScale : 1.0
            let oldLogicalY = max(0, scrollView.contentOffset.y) * oldScale
            let rawAnchor = floor(oldLogicalY / max(1, self.rowHeight))
            if rawAnchor.isFinite {
                anchorRow = min(self.totalRows - 1, UInt64(max(0, rawAnchor)))
            }
        }

        let needsHeaderRebuild = headersChanged || self.activeSort != activeSort
        let dataChanged = self.lastRevision != revision
            || self.totalRows != totalRows
            || self.highlightedRawRow != highlightedRawRow
            || self.highlightedColumn != highlightedColumn
            || self.searchHighlightText != searchHighlightText
            || self.searchCaseSensitive != searchCaseSensitive
            || heightChanged
            || colWidthsChanged

        self.engine = engine
        self.headers = headers
        self.totalRows = totalRows
        self.lastRevision = revision
        self.lastColWidthsRevision = columnWidthsRevision
        self.activeSort = activeSort
        self.highlightedRawRow = highlightedRawRow
        self.highlightedColumn = highlightedColumn
        self.searchHighlightText = searchHighlightText
        self.searchCaseSensitive = searchCaseSensitive
        self.rowHeight = clampedHeight
        self.defaultColWidth = clampedDefaultColW

        // Only overwrite columnWidths from external state when not actively dragging
        if colWidthsChanged && activeResizeColumn == nil {
            self.columnWidths = headers.indices.map { col in
                if let custom = customColumnWidths[col] {
                    return max(minColWidth, min(maxColWidth, CGFloat(custom)))
                }
                return clampedDefaultColW
            }
            rebuildColumnOffsets()
        } else if columnOffsets.count != headers.count + 1 {
            self.columnWidths = headers.indices.map { col in
                if let custom = customColumnWidths[col] {
                    return max(minColWidth, min(maxColWidth, CGFloat(custom)))
                }
                return clampedDefaultColW
            }
            rebuildColumnOffsets()
        }

        updateContentSize()
        if let anchor = anchorRow, totalRows > 0 {
            let newScale = scrollScale.isFinite && scrollScale > 0 ? scrollScale : 1.0
            let targetY = (CGFloat(min(anchor, totalRows - 1)) * clampedHeight) / newScale
            let maxOffset = max(0, scrollView.contentSize.height - scrollView.bounds.height)
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: min(maxOffset, max(0, targetY))), animated: false)
        }
        if needsHeaderRebuild {
            rebuildHeaders()
        } else if colWidthsChanged {
            layoutHeadersAndHandles()
        }
        if dataChanged || needsHeaderRebuild {
            renderVisibleArea(forceReload: true)
        }
    }

    private func rebuildColumnOffsets() {
        columnOffsets.removeAll(keepingCapacity: true)
        columnOffsets.reserveCapacity(columnWidths.count + 1)
        columnOffsets.append(0)
        var sum: CGFloat = 0
        for w in columnWidths {
            sum += w
            columnOffsets.append(sum)
        }
    }

    func scrollToLogicalRow(_ row: UInt64) {
        guard totalRows > 0 else { return }
        let clampedRow = min(row, totalRows - 1)
        let logicalY = CGFloat(clampedRow) * rowHeight
        let targetPhysicalY = logicalY / scrollScale
        let maxOffset = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        let centered = max(0, min(maxOffset, targetPhysicalY - scrollView.bounds.height * 0.35))
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: centered), animated: false)
        renderVisibleArea(forceReload: true)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        renderVisibleArea()
        showScrubberIndicator()
    }

    private func updateContentSize() {
        let size = CGSize(width: totalContentWidth, height: max(rowHeight, physicalContentHeight))
        scrollView.contentSize = size
        contentHost.frame = CGRect(origin: .zero, size: size)
        headerContentView.frame = CGRect(x: -scrollView.contentOffset.x, y: 0, width: totalContentWidth, height: headerHeight)
        gutterContentView.frame = CGRect(x: 0, y: 0, width: rowGutterWidth, height: max(scrollView.bounds.height, physicalContentHeight))
    }

    private func rebuildHeaders() {
        headerButtons.values.forEach { $0.removeFromSuperview() }
        headerButtons.removeAll()
        resizeHandles.values.forEach { $0.removeFromSuperview() }
        resizeHandles.removeAll()

        let sepColor = UIColor.separator.cgColor
        for (col, title) in headers.enumerated() {
            let btn = UIButton(type: .system)
            var displayTitle = title
            if let sort = activeSort, sort.columnIndex == col {
                displayTitle += sort.ascending ? " ▲" : " ▼"
            }
            var config = UIButton.Configuration.plain()
            config.title = displayTitle
            config.baseForegroundColor = .label
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 14)
            config.titleLineBreakMode = .byTruncatingTail
            var titleAttrs = AttributeContainer()
            titleAttrs.uiKit.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
            config.attributedTitle = AttributedString(displayTitle, attributes: titleAttrs)
            btn.configuration = config
            btn.contentHorizontalAlignment = .leading
            btn.backgroundColor = .secondarySystemBackground
            btn.layer.borderColor = sepColor
            btn.layer.borderWidth = 0.5
            btn.tag = col
            btn.addTarget(self, action: #selector(handleHeaderTap(_:)), for: .touchUpInside)
            headerContentView.addSubview(btn)
            headerButtons[col] = btn

            // Excel-style drag handle centered on the column's right border (28 pt touch target)
            let handle = ColumnResizeHandle(columnIndex: col)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleColumnResizePan(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            handle.addGestureRecognizer(pan)

            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleColumnResizeDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            handle.addGestureRecognizer(doubleTap)

            headerContentView.addSubview(handle)
            resizeHandles[col] = handle
        }

        layoutHeadersAndHandles()
    }

    private func layoutHeadersAndHandles() {
        let handleWidth: CGFloat = 28
        for col in 0..<headers.count {
            guard col < columnWidths.count, col + 1 < columnOffsets.count else { continue }
            let x = columnOffsets[col]
            let w = columnWidths[col]
            headerButtons[col]?.frame = CGRect(x: x, y: 0, width: w, height: headerHeight)
            resizeHandles[col]?.frame = CGRect(x: x + w - handleWidth / 2, y: 0, width: handleWidth, height: headerHeight)
        }
    }

    // MARK: - Excel-Style Column Width Dragging

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let v = pan.velocity(in: headerContentView)
            // Prioritize horizontal dragging on the resize handle
            return abs(v.x) >= abs(v.y) * 0.6
        }
        return true
    }

    @objc private func handleColumnResizePan(_ gesture: UIPanGestureRecognizer) {
        guard let handle = gesture.view as? ColumnResizeHandle else { return }
        let col = handle.columnIndex
        guard col < columnWidths.count else { return }

        switch gesture.state {
        case .began:
            activeResizeColumn = col
            resizeStartWidth = columnWidths[col]
            hitLimitHapticFired = false
            hapticGenerator.prepare()
            hapticGenerator.impactOccurred()
            handle.refreshAppearance(isDragging: true)
            updateResizeGuide(for: col)
            resizeGuideLine.isHidden = false
            UIView.animate(withDuration: 0.12) {
                self.resizeWidthPill.alpha = 1
            }

        case .changed:
            let dx = gesture.translation(in: self).x
            let rawNew = resizeStartWidth + dx
            let clamped = max(minColWidth, min(maxColWidth, rawNew))
            if (rawNew <= minColWidth || rawNew >= maxColWidth) && !hitLimitHapticFired {
                hitLimitHapticFired = true
                hapticGenerator.impactOccurred()
            } else if rawNew > minColWidth && rawNew < maxColWidth {
                hitLimitHapticFired = false
            }

            columnWidths[col] = clamped
            rebuildColumnOffsets()
            updateContentSize()
            layoutHeadersAndHandles()
            renderVisibleArea(forceReload: false)
            updateResizeGuide(for: col)

        case .ended, .cancelled, .failed:
            let finalWidth = columnWidths[col]
            activeResizeColumn = nil
            handle.refreshAppearance(isDragging: false)
            resizeGuideLine.isHidden = true
            UIView.animate(withDuration: 0.18) {
                self.resizeWidthPill.alpha = 0
            }
            onColumnWidthChanged?(col, Double(finalWidth))

        default:
            break
        }
    }

    @objc private func handleColumnResizeDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard let handle = gesture.view as? ColumnResizeHandle else { return }
        let col = handle.columnIndex
        guard col < headers.count, col < columnWidths.count else { return }

        let fontSize: CGFloat = rowHeight < 29 ? 12 : 13
        let headerFont = UIFont.systemFont(ofSize: 13, weight: .semibold)
        let cellFont = UIFont.systemFont(ofSize: fontSize)

        var maxMeasured = (headers[col] as NSString).size(withAttributes: [.font: headerFont]).width + 36
        for (key, cell) in cellPool where cell.columnIndex == col {
            _ = key
            if let text = cell.lastText {
                let w = (text as NSString).size(withAttributes: [.font: cellFont]).width + 24
                if w > maxMeasured { maxMeasured = w }
            }
        }
        let fitted = max(64, min(420, ceil(maxMeasured)))
        columnWidths[col] = fitted
        rebuildColumnOffsets()
        updateContentSize()
        layoutHeadersAndHandles()
        renderVisibleArea(forceReload: false)
        hapticGenerator.impactOccurred()
        onColumnWidthChanged?(col, Double(fitted))
    }

    private func updateResizeGuide(for col: Int) {
        guard col + 1 < columnOffsets.count, col < columnWidths.count else { return }
        let guideX = rowGutterWidth + columnOffsets[col + 1] - scrollView.contentOffset.x
        resizeGuideLine.frame = CGRect(x: guideX - 1, y: 0, width: 2, height: bounds.height)

        let widthInt = Int(columnWidths[col].rounded())
        resizeWidthPill.text = "  \(widthInt) pt  "
        resizeWidthPill.sizeToFit()
        let pillW = max(68, resizeWidthPill.bounds.width + 8)
        let pillH: CGFloat = 22
        let clampedX = max(rowGutterWidth + 6, min(bounds.width - pillW - 6, guideX - pillW / 2))
        resizeWidthPill.frame = CGRect(x: clampedX, y: headerHeight + 8, width: pillW, height: pillH)
    }

    // MARK: - Virtualized Grid Rendering

    private func renderVisibleArea(forceReload: Bool = false) {
        guard bounds.width > 0, bounds.height > 0,
              scrollView.bounds.width > 0, scrollView.bounds.height > 0 else { return }

        let offset = scrollView.contentOffset
        headerContentView.frame.origin.x = -offset.x

        guard totalRows > 0, !headers.isEmpty, columnWidths.count == headers.count, let engine else {
            cellPool.values.forEach { $0.removeFromSuperview() }
            cellPool.removeAll()
            gutterLabels.values.forEach { $0.removeFromSuperview() }
            gutterLabels.removeAll()
            return
        }

        // Convert physical scroll Y to logical row range (strictly guarded against bounce/underflow/NaN)
        let scale = scrollScale.isFinite && scrollScale > 0 ? scrollScale : 1.0
        let rawOffsetY = offset.y.isFinite ? offset.y : 0
        let logicalTopY = rawOffsetY * scale
        let clampedLogicalTopY = max(0, logicalTopY)
        let visibleHeight = max(1, scrollView.bounds.height)

        let maxRowIndex = totalRows - 1
        let computedFirst = floor(clampedLogicalTopY / rowHeight)
        let safeFirstDouble = computedFirst.isFinite ? max(0, min(Double(maxRowIndex), computedFirst)) : 0
        let firstVisibleRow = UInt64(safeFirstDouble)
        let overscanRows: UInt64 = 3
        let startRow = firstVisibleRow > overscanRows ? firstVisibleRow - overscanRows : 0
        let visibleRowSpan = UInt64(max(1, ceil(visibleHeight / rowHeight))) + overscanRows * 2 + 1
        let endRow = min(totalRows, startRow + visibleRowSpan)
        guard startRow < endRow else { return }

        // Visible column range using variable-width prefix sums
        let maxCol = headers.count - 1
        let rawOffsetX = offset.x.isFinite ? max(0, offset.x) : 0
        let viewRightX = rawOffsetX + scrollView.bounds.width

        var firstCol = 0
        for c in 0...maxCol {
            if columnOffsets[c + 1] >= rawOffsetX {
                firstCol = max(0, c - 1)
                break
            }
            firstCol = max(0, maxCol - 1)
        }
        var lastCol = firstCol
        for c in firstCol...maxCol {
            lastCol = c
            if columnOffsets[c] > viewRightX {
                lastCol = min(maxCol, c + 1)
                break
            }
        }
        lastCol = max(firstCol, min(maxCol, lastCol))

        // Reconcile gutter labels using signed CGFloat math (prevents UInt64 underflow!)
        var activeGutterKeys = Set<UInt64>()
        let separatorColor = UIColor.separator.cgColor
        for row in startRow..<endRow {
            activeGutterKeys.insert(row)
            let localY = CGFloat(row) * rowHeight - logicalTopY
            let label: UILabel
            if let existing = gutterLabels[row] {
                label = existing
            } else {
                label = UILabel()
                label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                label.textColor = .secondaryLabel
                label.textAlignment = .right
                label.layer.borderColor = separatorColor
                label.layer.borderWidth = 0.25
                gutterClipView.addSubview(label)
                gutterLabels[row] = label
            }
            label.frame = CGRect(x: 0, y: localY, width: rowGutterWidth - 6, height: rowHeight)
            label.text = "\(row + 1)"
            let rawRow = engine.rawRowIndex(forDisplayRow: row)
            label.backgroundColor = (rawRow == highlightedRawRow)
                ? UIColor.systemYellow.withAlphaComponent(0.28)
                : .secondarySystemBackground
        }
        for (row, label) in gutterLabels where !activeGutterKeys.contains(row) {
            label.removeFromSuperview()
            gutterLabels.removeValue(forKey: row)
        }

        // Reconcile visible cells
        var activeCellKeys = Set<String>()
        for row in startRow..<endRow {
            let fields = engine.row(atDisplayIndex: row, maxDisplayChars: 160)
            let rawRow = engine.rawRowIndex(forDisplayRow: row)
            let isRowHit = (rawRow == highlightedRawRow)
            let rowY: CGFloat
            if scale == 1.0 {
                rowY = CGFloat(row) * rowHeight
            } else {
                let screenY = CGFloat(row) * rowHeight - logicalTopY
                rowY = rawOffsetY + screenY
            }

            for col in firstCol...lastCol {
                let key = "\(row):\(col)"
                activeCellKeys.insert(key)

                let cell: GridCellButton
                if let existing = cellPool[key] {
                    cell = existing
                } else {
                    cell = GridCellButton()
                    cell.layer.borderColor = separatorColor
                    cell.addTarget(self, action: #selector(handleCellTap(_:)), for: .touchUpInside)
                    contentHost.addSubview(cell)
                    cellPool[key] = cell
                }

                cell.displayRow = row
                cell.columnIndex = col
                cell.frame = CGRect(x: columnOffsets[col], y: rowY, width: columnWidths[col], height: rowHeight)

                let text = col < fields.count ? fields[col] : ""
                let isExactHitCell = isRowHit && (highlightedColumn == nil || highlightedColumn == col)
                let baseBg: UIColor
                if isExactHitCell {
                    baseBg = UIColor.systemYellow.withAlphaComponent(0.32)
                } else if isRowHit {
                    baseBg = UIColor.systemYellow.withAlphaComponent(0.14)
                } else {
                    baseBg = (row % 2 == 0) ? .systemBackground : .secondarySystemBackground.withAlphaComponent(0.45)
                }
                cell.backgroundColor = baseBg

                if forceReload || cell.lastText != text || cell.lastHighlight != searchHighlightText {
                    cell.lastText = text
                    cell.lastHighlight = searchHighlightText
                    let fontSize: CGFloat = rowHeight < 29 ? 12 : 13
                    cell.setFormattedText(text, highlight: searchHighlightText, caseSensitive: searchCaseSensitive, fontSize: fontSize)
                }
            }
        }

        for (key, cell) in cellPool where !activeCellKeys.contains(key) {
            cell.removeFromSuperview()
            cellPool.removeValue(forKey: key)
        }
    }

    private func showScrubberIndicator() {
        guard totalRows > 0 else { return }
        let scale = scrollScale.isFinite && scrollScale > 0 ? scrollScale : 1.0
        let logicalY = max(0, scrollView.contentOffset.y) * scale
        let computed = logicalY.isFinite ? max(0, floor(logicalY / rowHeight)) : 0
        let currentRow = min(totalRows, UInt64(min(Double(totalRows - 1), computed)) + 1)
        scrubberPill.text = "  \(currentRow.formatted()) / \(totalRows.formatted())  "
        scrubberPill.sizeToFit()
        let pillW = max(92, scrubberPill.bounds.width + 8)
        scrubberPill.frame = CGRect(x: bounds.width - pillW - 14, y: headerHeight + 10, width: pillW, height: 24)
        scrubberPill.alpha = 1

        hidePillWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.25) {
                self?.scrubberPill.alpha = 0
            }
        }
        hidePillWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    @objc private func handleHeaderTap(_ sender: UIButton) {
        onColumnHeaderTap?(sender.tag)
    }

    @objc private func handleCellTap(_ sender: GridCellButton) {
        onCellTap?(sender.displayRow, sender.columnIndex)
    }
}

/// Touch-friendly vertical resize grip positioned over the right border of each header cell.
private final class ColumnResizeHandle: UIView {
    let columnIndex: Int
    private let indicatorBar = UIView()

    init(columnIndex: Int) {
        self.columnIndex = columnIndex
        super.init(frame: .zero)
        isUserInteractionEnabled = true
        backgroundColor = .clear
        indicatorBar.layer.cornerRadius = 1.25
        indicatorBar.isUserInteractionEnabled = false
        addSubview(indicatorBar)
        refreshAppearance(isDragging: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let barW: CGFloat = indicatorBar.tag == 1 ? 3 : 2
        let barH: CGFloat = indicatorBar.tag == 1 ? bounds.height - 8 : 18
        indicatorBar.frame = CGRect(
            x: (bounds.width - barW) / 2,
            y: (bounds.height - barH) / 2,
            width: barW,
            height: barH
        )
    }

    func refreshAppearance(isDragging: Bool) {
        indicatorBar.tag = isDragging ? 1 : 0
        indicatorBar.backgroundColor = isDragging ? .tintColor : .tertiaryLabel
        setNeedsLayout()
    }
}

private final class GridCellButton: UIControl {
    var displayRow: UInt64 = 0
    var columnIndex: Int = 0
    var lastText: String?
    var lastHighlight: String?

    private let textLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.borderColor = UIColor.separator.cgColor
        layer.borderWidth = 0.25
        textLabel.font = .systemFont(ofSize: 13)
        textLabel.textColor = .label
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.isUserInteractionEnabled = false
        addSubview(textLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        textLabel.frame = bounds.insetBy(dx: 8, dy: 2)
    }

    func setFormattedText(_ text: String, highlight: String, caseSensitive: Bool, fontSize: CGFloat = 13) {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ↵ ")
        let font = UIFont.systemFont(ofSize: fontSize)
        if !highlight.isEmpty {
            let attr = NSMutableAttributedString(
                string: singleLine,
                attributes: [
                    .font: font,
                    .foregroundColor: UIColor.label
                ]
            )
            let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
            let ns = singleLine as NSString
            var searchRange = NSRange(location: 0, length: ns.length)
            while searchRange.location < ns.length {
                let found = ns.range(of: highlight, options: options, range: searchRange)
                if found.location == NSNotFound { break }
                attr.addAttributes([
                    .backgroundColor: UIColor.systemOrange.withAlphaComponent(0.45),
                    .foregroundColor: UIColor.label
                ], range: found)
                let nextLoc = found.location + max(1, found.length)
                searchRange = NSRange(location: nextLoc, length: ns.length - nextLoc)
            }
            textLabel.attributedText = attr
        } else {
            textLabel.attributedText = nil
            textLabel.font = font
            textLabel.text = singleLine
        }
    }
}
