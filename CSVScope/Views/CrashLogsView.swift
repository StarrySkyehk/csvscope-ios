import SwiftUI
import UIKit

struct ShareSheetView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct CrashLogsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var logs: [CrashReporter.LogEntry] = []
    @State private var selectedEntry: CrashReporter.LogEntry?
    @State private var exportURL: URL?
    @State private var showExportSheet = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        do {
                            exportURL = try CrashReporter.shared.exportCombinedReport()
                            showExportSheet = true
                        } catch {
                            errorText = error.localizedDescription
                        }
                    } label: {
                        Label("导出完整崩溃与诊断报告 (.txt)", systemImage: "square.and.arrow.up")
                    }

                    if !logs.isEmpty {
                        Button("清空历史日志", role: .destructive) {
                            CrashReporter.shared.clearAllLogs()
                            logs = CrashReporter.shared.listLogs()
                        }
                    }
                } footer: {
                    Text("所有日志仅保存在本机，不会自动上传。导出后可保存至「文件」App 或发送排查。")
                }

                Section("本地记录 (\(logs.count))") {
                    if logs.isEmpty {
                        Text("暂无崩溃记录")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(logs) { entry in
                            Button {
                                selectedEntry = entry
                            } label: {
                                HStack {
                                    Image(systemName: entry.isCrashSignalOrException ? "exclamationmark.triangle.fill" : "doc.text")
                                        .foregroundStyle(entry.isCrashSignalOrException ? Color.red : Color.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.name)
                                            .font(.subheadline.monospaced())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("\(entry.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("崩溃原因与诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                logs = CrashReporter.shared.listLogs()
            }
            .sheet(item: $selectedEntry) { entry in
                NavigationStack {
                    ScrollView([.vertical, .horizontal]) {
                        Text(CrashReporter.shared.readLog(at: entry.url))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .padding()
                    }
                    .navigationTitle(entry.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                UIPasteboard.general.string = CrashReporter.shared.readLog(at: entry.url)
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("关闭") { selectedEntry = nil }
                        }
                    }
                }
            }
            .sheet(isPresented: $showExportSheet) {
                if let url = exportURL {
                    ShareSheetView(activityItems: [url])
                }
            }
            .alert("导出失败", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(errorText ?? "")
            }
        }
    }
}
