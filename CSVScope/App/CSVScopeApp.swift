import SwiftUI

@main
struct CSVScopeApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = DocumentSession()

    init() {
        CrashReporter.shared.install()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(session: session)
                .preferredColorScheme(session.appearanceMode.colorScheme)
                .onOpenURL { url in
                    CrashReporter.shared.recordEvent("onOpenURL: \(url.lastPathComponent)")
                    session.handleIncomingURL(url)
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                CrashReporter.shared.markActive()
            case .background:
                CrashReporter.shared.markCleanBackgroundOrExit()
            default:
                break
            }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开 CSV 文件…") {
                    session.isShowingFileImporter = true
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("导出 / 另存为…") {
                    session.exportCurrentCSV()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(session.descriptor == nil)
            }

            CommandMenu("视图与搜索") {
                Button("搜索…") {
                    session.isSearchVisible = true
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(session.descriptor == nil)

                Button("下一个匹配") {
                    session.nextMatch()
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(session.searchMatchCount == 0)

                Button("上一个匹配") {
                    session.previousMatch()
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(session.searchMatchCount == 0)

                Divider()

                Button("跳转到行…") {
                    session.isShowingJumpSheet = true
                }
                .keyboardShortcut("j", modifiers: .command)
                .disabled(session.descriptor == nil)

                Button("筛选条件…") {
                    session.isShowingFilterSheet = true
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(session.descriptor == nil)

                Button("显示 / 隐藏列统计") {
                    if session.isShowingStatsInspector {
                        session.isShowingStatsInspector = false
                    } else if session.descriptor != nil {
                        session.inspectColumnStats(session.selectedStatsColumn ?? 0)
                    }
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(session.descriptor == nil)

                Divider()

                Button(session.appearanceMode == .dark ? "切换浅色模式" : "切换暗黑模式") {
                    session.toggleDarkMode()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Button(session.isEditModeEnabled ? "退出高级编辑模式" : "进入高级编辑模式") {
                    session.isEditModeEnabled.toggle()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(session.descriptor == nil)
            }
        }
    }
}
