import SwiftUI
import UIKit

struct CellDetailView: View {
    let cell: SelectedCell
    @Bindable var session: DocumentSession
    @Environment(\.dismiss) private var dismiss
    @State private var draftText: String = ""
    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("第 \(cell.displayRowIndex + 1) 行", systemImage: "number")
                    Spacer()
                    Text(cell.columnName)
                        .font(.subheadline.weight(.semibold))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal)

                if session.isEditModeEnabled {
                    TextEditor(text: $draftText)
                        .font(.body.monospaced())
                        .padding(8)
                        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal)

                    Text("高级编辑模式：修改保存在本地增量日志中，不直接改写原文件；可通过右上角菜单导出。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                } else {
                    ScrollView {
                        Text(cell.value.isEmpty ? "（空值）" : cell.value)
                            .font(.body.monospaced())
                            .foregroundStyle(cell.value.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
                }

                HStack {
                    Button {
                        UIPasteboard.general.string = session.isEditModeEnabled ? draftText : cell.value
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copied = false
                        }
                    } label: {
                        Label(copied ? "已复制" : "复制内容", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)
                .padding(.bottom)
            }
            .padding(.top, 8)
            .navigationTitle("单元格详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if session.isEditModeEnabled {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存修改") {
                            session.saveCellEdit(
                                rawRow: cell.rawRowIndex,
                                col: cell.columnIndex,
                                oldValue: cell.value,
                                newValue: draftText
                            )
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                draftText = cell.value
            }
        }
    }
}
