import SwiftUI
import CSVScopeCore

struct ContentView: View {
    @Bindable var session: DocumentSession
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var columnActionIndex: Int?
    @State private var showColumnActionDialog = false

    var body: some View {
        Group {
            if sizeClass == .regular {
                // iPad Split View / Stage Manager layout
                NavigationSplitView {
                    sidebarContent
                        .navigationTitle("CSVScope")
                } detail: {
                    mainArea
                }
            } else {
                // iPhone compact layout
                NavigationStack {
                    mainArea
                }
            }
        }
        .sheet(isPresented: $session.isShowingFilterSheet) {
            FilterSheetView(session: session)
        }
        .sheet(isPresented: $session.isShowingJumpSheet) {
            JumpToRowSheet(session: session)
        }
        .sheet(isPresented: $session.isShowingSettings) {
            SettingsView(session: session)
        }
        .sheet(isPresented: $session.isShowingCrashLogs) {
            CrashLogsView()
        }
        .sheet(item: $session.selectedCell) { cell in
            CellDetailView(cell: cell, session: session)
        }
        .sheet(isPresented: $session.isShowingExportSheet) {
            if let url = session.exportedFileURL {
                ShareSheetView(activityItems: [url])
            }
        }
        .sheet(isPresented: Binding(
            get: { session.isShowingStatsInspector && sizeClass != .regular },
            set: { if !$0 { session.isShowingStatsInspector = false } }
        )) {
            StatsInspectorView(session: session)
        }
        .confirmationDialog(
            columnDialogTitle,
            isPresented: $showColumnActionDialog,
            titleVisibility: .visible
        ) {
            if let col = columnActionIndex {
                Button("升序排序 ▲") {
                    session.sortByColumn(col, ascending: true)
                }
                Button("降序排序 ▼") {
                    session.sortByColumn(col, ascending: false)
                }
                Button("查看列统计") {
                    session.inspectColumnStats(col)
                }
                Button("在此列搜索") {
                    session.searchQuery.columnIndex = col
                    session.isSearchVisible = true
                }
                Button("筛选此列") {
                    session.filterConditions = [FilterCondition(columnIndex: col, op: .contains, value: "")]
                    session.isShowingFilterSheet = true
                }
                if session.activeSort != nil {
                    Button("清除排序", role: .destructive) {
                        session.clearSort()
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { session.errorMessage != nil },
                set: { if !$0 { session.errorMessage = nil } }
            )
        ) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(session.errorMessage ?? "")
        }
    }

    private var columnDialogTitle: String {
        guard let col = columnActionIndex,
              let headers = session.descriptor?.headers,
              col < headers.count else {
            return "列操作"
        }
        return "列：\(headers[col])"
    }

    private var sidebarContent: some View {
        List {
            Section {
                Button {
                    session.presentFilePicker()
                } label: {
                    Label("从「文件」打开…", systemImage: "folder")
                }

                Button {
                    session.openDemoDataset()
                } label: {
                    Label("打开演示数据（1万行）", systemImage: "tablecells")
                }
            }

            if !session.recentFiles.isEmpty {
                Section("最近文件") {
                    ForEach(session.recentFiles) { item in
                        Button {
                            session.openRecent(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                Text(ByteCountFormatter.string(fromByteCount: Int64(item.fileSize), countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            if let desc = session.descriptor {
                Section("当前文件信息") {
                    LabeledContent("编码", value: desc.encoding.displayName)
                    LabeledContent("分隔符", value: desc.delimiter.displayName)
                    LabeledContent("列数", value: "\(desc.columnCount)")
                    LabeledContent("显示行数", value: session.visibleRowCount.formatted())
                    LabeledContent("文件大小", value: ByteCountFormatter.string(fromByteCount: Int64(desc.fileSize), countStyle: .file))
                }
            }

            Section {
                Button {
                    session.isShowingSettings = true
                } label: {
                    Label("设置与暗黑模式", systemImage: "gearshape")
                }

                Button {
                    session.isShowingCrashLogs = true
                } label: {
                    Label("崩溃日志与导出", systemImage: "ant.fill")
                }
            }
        }
    }

    @ViewBuilder
    private var mainArea: some View {
        if let desc = session.descriptor {
            VStack(spacing: 0) {
                if session.isSearchVisible {
                    SearchBarView(session: session)
                    Divider()
                }

                statusBanner(desc: desc)

                HStack(spacing: 0) {
                    ZStack {
                        VirtualizedGridView(
                            session: session,
                            engine: session.engine,
                            headers: desc.headers,
                            totalRows: session.visibleRowCount,
                            revision: session.gridRevision,
                            activeSort: session.activeSort,
                            highlightedRawRow: session.highlightedRawRow,
                            highlightedColumn: session.highlightedColumn,
                            searchHighlightText: session.searchQuery.mode == .literal ? session.searchQuery.text : "",
                            searchCaseSensitive: session.searchQuery.caseSensitive,
                            rowHeight: CGFloat(session.rowHeight),
                            defaultColumnWidth: CGFloat(session.defaultColumnWidth),
                            customColumnWidths: session.columnWidths,
                            columnWidthsRevision: session.columnWidthsRevision,
                            onColumnWidthChanged: { col, newWidth in
                                session.setColumnWidth(col, width: newWidth)
                            },
                            scrollToRow: session.pendingScrollToRow,
                            onScrolledToRow: {
                                session.pendingScrollToRow = nil
                            },
                            onCellTap: { displayRow, col in
                                session.selectCell(displayRow: displayRow, columnIndex: col)
                            },
                            onColumnHeaderTap: { col in
                                columnActionIndex = col
                                showColumnActionDialog = true
                            }
                        )

                        if session.visibleRowCount == 0 && session.activeFilterCount > 0 && !session.isFiltering {
                            VStack(spacing: 12) {
                                Image(systemName: "line.3.horizontal.decrease.circle")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text("当前筛选没有匹配行")
                                    .font(.headline)
                                Button("清除筛选条件") {
                                    session.clearFilters()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            .padding(24)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        }
                    }

                    if sizeClass == .regular && session.isShowingStatsInspector {
                        Divider()
                        StatsInspectorView(session: session)
                            .frame(width: 320)
                    }
                }
            }
            .navigationTitle(desc.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if sizeClass != .regular {
                        Button {
                            session.closeCurrentDocument()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .accessibilityLabel("关闭文件")
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            session.isSearchVisible.toggle()
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("搜索")

                    Button {
                        session.isShowingFilterSheet = true
                    } label: {
                        Image(systemName: session.activeFilterCount > 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("筛选")

                    Button {
                        if session.isShowingStatsInspector {
                            session.isShowingStatsInspector = false
                        } else {
                            session.inspectColumnStats(session.selectedStatsColumn ?? 0)
                        }
                    } label: {
                        Image(systemName: "chart.bar.xaxis")
                    }
                    .accessibilityLabel("列统计")

                    Menu {
                        Button {
                            session.isShowingJumpSheet = true
                        } label: {
                            Label("跳转到行…", systemImage: "arrow.down.to.line")
                        }

                        Button {
                            session.toggleDarkMode()
                        } label: {
                            Label(
                                session.appearanceMode == .dark ? "切换浅色模式" : "切换暗黑模式",
                                systemImage: session.appearanceMode == .dark ? "sun.max" : "moon"
                            )
                        }

                        Menu {
                            ForEach(RowSpacingPreset.allCases) { preset in
                                Button {
                                    session.rowHeight = preset.rawValue
                                } label: {
                                    if abs(session.rowHeight - preset.rawValue) < 1 {
                                        Label("\(preset.displayName) (\(Int(preset.rawValue))pt)", systemImage: "checkmark")
                                    } else {
                                        Text("\(preset.displayName) (\(Int(preset.rawValue))pt)")
                                    }
                                }
                            }
                        } label: {
                            Label("行间距 (\(Int(session.rowHeight))pt)", systemImage: "arrow.up.and.down.text.horizontal")
                        }

                        if !session.columnWidths.isEmpty {
                            Button {
                                session.resetColumnWidths()
                            } label: {
                                Label("重置全部列宽", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                            }
                        }

                        Button {
                            session.isEditModeEnabled.toggle()
                        } label: {
                            Label(
                                session.isEditModeEnabled ? "退出高级编辑模式" : "启用高级编辑模式",
                                systemImage: session.isEditModeEnabled ? "lock.open" : "lock"
                            )
                        }

                        if session.isEditModeEnabled {
                            Button {
                                session.undoEdit()
                            } label: {
                                Label("撤销", systemImage: "arrow.uturn.backward")
                            }
                            .disabled(!session.canUndo)

                            Button {
                                session.redoEdit()
                            } label: {
                                Label("重做", systemImage: "arrow.uturn.forward")
                            }
                            .disabled(!session.canRedo)
                        }

                        Divider()

                        Button {
                            session.exportCurrentCSV()
                        } label: {
                            Label("导出 CSV…", systemImage: "square.and.arrow.up")
                        }

                        Button {
                            session.isShowingCrashLogs = true
                        } label: {
                            Label("导出崩溃与诊断日志…", systemImage: "ant")
                        }

                        Button {
                            session.isShowingSettings = true
                        } label: {
                            Label("编码 / 分隔符与设置", systemImage: "slider.horizontal.3")
                        }

                        Button {
                            session.presentFilePicker()
                        } label: {
                            Label("打开其他文件…", systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多操作")
                }
            }
        } else {
            WelcomeView(session: session)
        }
    }

    private func statusBanner(desc: CSVDocumentDescriptor) -> some View {
        VStack(spacing: 0) {
            if session.isIndexing {
                ProgressView(value: session.indexProgress)
                    .progressViewStyle(.linear)
            } else if session.isSorting {
                ProgressView(value: session.sortProgress)
                    .progressViewStyle(.linear)
            }

            HStack(spacing: 10) {
                Text(desc.encoding.displayName)
                Text("·")
                Text("分隔符 \(desc.delimiter.shortName)")
                Text("·")
                Text("\(session.visibleRowCount.formatted()) 行")

                if session.isIndexing {
                    Text("索引中 \(Int(session.indexProgress * 100))%")
                        .foregroundStyle(Color.accentColor)
                } else if session.isSorting {
                    Text("排序中 \(Int(session.sortProgress * 100))%")
                        .foregroundStyle(Color.accentColor)
                } else if session.isFiltering {
                    Text("筛选中…")
                        .foregroundStyle(Color.accentColor)
                }

                if session.activeFilterCount > 0 {
                    Button {
                        session.clearFilters()
                    } label: {
                        Label("筛选 \(session.activeFilterCount) 项 ×", systemImage: "line.3.horizontal.decrease.circle.fill")
                    }
                    .foregroundStyle(Color.accentColor)
                }

                if let sort = session.activeSort {
                    Button {
                        session.clearSort()
                    } label: {
                        Text("\(sort.ascending ? "▲" : "▼") 排序 ×")
                    }
                    .foregroundStyle(Color.accentColor)
                }

                Spacer()

                if session.isEditModeEnabled {
                    Label("编辑中 (\(session.editCount))", systemImage: "pencil")
                        .foregroundStyle(.orange)
                } else {
                    Label("只读", systemImage: "lock.fill")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color(uiColor: .secondarySystemBackground))
            Divider()
        }
    }
}
