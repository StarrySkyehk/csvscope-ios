import SwiftUI
import CSVScopeCore

struct FilterSheetView: View {
    @Bindable var session: DocumentSession
    @Environment(\.dismiss) private var dismiss
    @State private var draftConditions: [FilterCondition] = []

    var body: some View {
        NavigationStack {
            Form {
                if let headers = session.descriptor?.headers, !headers.isEmpty {
                    Section {
                        ForEach($draftConditions) { $cond in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Picker("列", selection: $cond.columnIndex) {
                                        ForEach(Array(headers.enumerated()), id: \.offset) { idx, name in
                                            Text(name).tag(idx)
                                        }
                                    }
                                    .labelsHidden()

                                    Picker("条件", selection: $cond.op) {
                                        ForEach(FilterCondition.Operator.allCases) { op in
                                            Text(op.rawValue).tag(op)
                                        }
                                    }
                                    .labelsHidden()
                                }

                                if cond.op.requiresValue {
                                    HStack {
                                        TextField("输入筛选值", text: $cond.value)
                                            .textInputAutocapitalization(.never)
                                            .autocorrectionDisabled()
                                        Toggle("Aa", isOn: $cond.caseSensitive)
                                            .toggleStyle(.button)
                                            .controlSize(.small)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .onDelete { offsets in
                            draftConditions.remove(atOffsets: offsets)
                        }

                        Button {
                            draftConditions.append(FilterCondition(columnIndex: 0, op: .contains, value: ""))
                        } label: {
                            Label("添加筛选条件", systemImage: "plus.circle")
                        }
                    } footer: {
                        Text("多个条件之间为 AND（同时满足）关系。筛选采用流式扫描，不占用全量内存。")
                    }
                } else {
                    Text("当前没有可筛选的列。")
                        .foregroundStyle(.secondary)
                }

                if session.activeFilterCount > 0 {
                    Section {
                        Button("清除全部筛选", role: .destructive) {
                            session.clearFilters()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("筛选条件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        session.applyFilters(draftConditions)
                        dismiss()
                    }
                }
            }
            .onAppear {
                if session.filterConditions.isEmpty {
                    draftConditions = [FilterCondition(columnIndex: 0, op: .contains, value: "")]
                } else {
                    draftConditions = session.filterConditions
                }
            }
        }
    }
}
