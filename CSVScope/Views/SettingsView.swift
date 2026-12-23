import SwiftUI
import CSVScopeCore

struct SettingsView: View {
    @Bindable var session: DocumentSession
    @Environment(\.dismiss) private var dismiss

    @State private var selectedEncoding: DetectedEncoding = .utf8
    @State private var selectedDelimiter: CSVDelimiter = .comma
    @State private var hasHeader = true
    @State private var cacheSizeText = ""
    @State private var crashLogCount = 0
    @State private var exportURL: URL?
    @State private var showExportSheet = false
    @State private var showCrashLogs = false
    @State private var exportError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("外观与暗黑模式") {
                    Picker("显示主题", selection: $session.appearanceMode) {
                        ForEach(AppAppearanceMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Picker("预设档位", selection: Binding(
                        get: {
                            RowSpacingPreset.allCases.min(by: { abs($0.rawValue - session.rowHeight) < abs($1.rawValue - session.rowHeight) }) ?? .standard
                        },
                        set: { preset in
                            session.rowHeight = preset.rawValue
                        }
                    )) {
                        ForEach(RowSpacingPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("行高 / 行间距")
                            Spacer()
                            Text("\(Int(session.rowHeight)) pt")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $session.rowHeight, in: 24...72, step: 2)
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("表格行间距与列宽")
                } footer: {
                    Text("行高支持 24–72 pt 调节；竖向列宽可直接拖动表头右侧竖线自由调整（双击竖线自动适配内容宽度），调整结果按文件自动记住。")
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("默认列宽")
                            Spacer()
                            Text("\(Int(session.defaultColumnWidth)) pt")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $session.defaultColumnWidth, in: 64...400, step: 4)
                    }
                    .padding(.vertical, 2)

                    if session.descriptor != nil && !session.columnWidths.isEmpty {
                        Button("重置当前文件自定义列宽", role: .destructive) {
                            session.resetColumnWidths()
                        }
                    }
                }

                if session.descriptor != nil {
                    Section("解析配置（当前文件）") {
                        Picker("字符编码", selection: $selectedEncoding) {
                            ForEach(DetectedEncoding.allCases) { enc in
                                Text(enc.displayName).tag(enc)
                            }
                        }

                        Picker("字段分隔符", selection: $selectedDelimiter) {
                            ForEach(CSVDelimiter.allCases) { delim in
                                Text(delim.displayName).tag(delim)
                            }
                        }

                        Toggle("首行为表头", isOn: $hasHeader)

                        Button("应用并重新索引") {
                            session.reloadWithSettings(
                                encoding: selectedEncoding,
                                delimiter: selectedDelimiter,
                                hasHeader: hasHeader
                            )
                            dismiss()
                        }
                    }

                    Section {
                        Toggle("高级编辑模式", isOn: $session.isEditModeEnabled)
                    } header: {
                        Text("编辑保护")
                    } footer: {
                        Text("默认关闭以保持只读安全。开启后可编辑单元格，修改仅写入本地 WAL 增量日志，不会覆盖原始文件。")
                    }
                }

                Section {
                    LabeledContent("已记录崩溃文件", value: "\(crashLogCount)")

                    Button {
                        showCrashLogs = true
                    } label: {
                        Label("查看崩溃原因与会话日志", systemImage: "doc.text.magnifyingglass")
                    }

                    Button {
                        do {
                            exportURL = try CrashReporter.shared.exportCombinedReport()
                            showExportSheet = true
                        } catch {
                            exportError = error.localizedDescription
                        }
                    } label: {
                        Label("导出崩溃报告文件 (.txt)", systemImage: "square.and.arrow.up")
                    }
                } header: {
                    Text("诊断与崩溃报告")
                } footer: {
                    Text("自动捕获未处理异常、致命信号与会话操作记录，全部仅保存在本机，可一键导出文件用于排查。")
                }

                Section {
                    LabeledContent("索引缓存占用", value: cacheSizeText)
                    Button("清理全部索引缓存", role: .destructive) {
                        CacheManager.clearAllCaches()
                        cacheSizeText = CacheManager.formattedCacheSize()
                    }
                } header: {
                    Text("本地缓存")
                } footer: {
                    Text("索引侧车文件（rows.idx、stats.json 等）仅保存在本机 Caches 目录，默认 LRU 配额 500 MB，清理后可随时重建。")
                }

                Section("隐私与安全") {
                    Label("100% 本地处理，无网络上传、无统计追踪", systemImage: "hand.raised.shield.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    LabeledContent("版本", value: "0.1.5 (MVP)")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                if let desc = session.descriptor {
                    selectedEncoding = desc.encoding
                    selectedDelimiter = desc.delimiter
                    hasHeader = desc.hasHeader
                }
                cacheSizeText = CacheManager.formattedCacheSize()
                crashLogCount = CrashReporter.shared.crashReportCount
            }
            .sheet(isPresented: $showCrashLogs) {
                CrashLogsView()
            }
            .sheet(isPresented: $showExportSheet) {
                if let url = exportURL {
                    ShareSheetView(activityItems: [url])
                }
            }
            .alert("导出失败", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(exportError ?? "")
            }
        }
    }
}
