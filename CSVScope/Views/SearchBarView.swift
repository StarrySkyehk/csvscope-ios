import SwiftUI
import CSVScopeCore

struct SearchBarView: View {
    @Bindable var session: DocumentSession
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索内容…", text: $session.searchQuery.text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($isFocused)
                        .onSubmit {
                            session.runSearch()
                        }
                    if !session.searchQuery.text.isEmpty {
                        Button {
                            session.clearSearch()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))

                Button("搜索") {
                    session.runSearch()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    session.isSearchVisible = false
                } label: {
                    Text("完成")
                        .font(.subheadline)
                }
            }

            HStack(spacing: 10) {
                // Scope picker: full text or single column
                if let headers = session.descriptor?.headers {
                    Picker("列范围", selection: $session.searchQuery.columnIndex) {
                        Text("全部列").tag(Int?.none)
                        ForEach(Array(headers.enumerated()), id: \.offset) { idx, name in
                            Text(name).tag(Int?.some(idx))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                }

                // Mode toggle: literal vs regex
                Toggle(isOn: Binding(
                    get: { session.searchQuery.mode == .regex },
                    set: { session.searchQuery.mode = $0 ? .regex : .literal }
                )) {
                    Text(".*")
                        .font(.caption.monospaced().bold())
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .help("正则表达式模式")

                // Case sensitive toggle
                Toggle(isOn: $session.searchQuery.caseSensitive) {
                    Text("Aa")
                        .font(.caption.bold())
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .help("区分大小写")

                Spacer()

                if session.searchMatchCount > 0 {
                    Text("\(session.currentMatchIndex + 1)/\(session.searchMatchCount.formatted())")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Button {
                        session.previousMatch()
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("上一个匹配")

                    Button {
                        session.nextMatch()
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("下一个匹配")
                } else if session.isSearching {
                    ProgressView()
                        .controlSize(.small)
                    Text("\(Int(session.searchProgress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let error = session.searchErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemBackground))
        .onAppear {
            isFocused = true
        }
    }
}
