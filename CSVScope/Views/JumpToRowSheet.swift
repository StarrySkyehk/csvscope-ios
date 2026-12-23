import SwiftUI

struct JumpToRowSheet: View {
    @Bindable var session: DocumentSession
    @Environment(\.dismiss) private var dismiss
    @State private var rowInput = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("输入行号 (1 – \(session.visibleRowCount.formatted()))", text: $rowInput)
                        .keyboardType(.numberPad)
                        .focused($isFocused)
                } footer: {
                    Text("当前视图共 \(session.visibleRowCount.formatted()) 行，支持 O(1) 随机跳转。")
                }
            }
            .navigationTitle("跳转到行")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("跳转") {
                        performJump()
                    }
                    .disabled(parsedRow == nil)
                }
            }
            .onAppear {
                isFocused = true
            }
        }
        .presentationDetents([.height(220)])
    }

    private var parsedRow: UInt64? {
        guard let num = UInt64(rowInput.trimmingCharacters(in: .whitespaces)),
              num >= 1, num <= max(1, session.visibleRowCount) else {
            return nil
        }
        return num - 1
    }

    private func performJump() {
        if let target = parsedRow {
            session.pendingScrollToRow = target
            dismiss()
        }
    }
}
