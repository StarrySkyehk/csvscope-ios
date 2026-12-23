import SwiftUI

struct WelcomeView: View {
    var session: DocumentSession

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    Image(systemName: "tablecells.badge.ellipsis")
                        .font(.system(size: 54))
                        .foregroundStyle(Color.accentColor)

                    Text("CSVScope")
                        .font(.largeTitle.bold())

                    Text("流式解析 · 虚拟化网格 · 百万行本地秒开")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 36)

                VStack(spacing: 12) {
                    Button {
                        session.isShowingFileImporter = true
                    } label: {
                        Label("从「文件」App 打开 CSV", systemImage: "folder.fill")
                            .frame(maxWidth: 340)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        session.openDemoDataset()
                    } label: {
                        Label("加载 10,000 行演示文件", systemImage: "sparkles")
                            .frame(maxWidth: 340)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

                if !session.recentFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("最近打开")
                                .font(.headline)
                            Spacer()
                            Button("清空", role: .destructive) {
                                session.clearRecents()
                            }
                            .font(.caption)
                        }

                        ForEach(session.recentFiles) { item in
                            Button {
                                session.openRecent(item)
                            } label: {
                                HStack {
                                    Image(systemName: "doc.text")
                                        .foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(item.fileSize), countStyle: .file))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(12)
                                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                    .frame(maxWidth: 480)
                    .padding(.horizontal)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Label("所有数据处理 100% 在本地完成，绝不上传服务器", systemImage: "hand.raised.shield.fill")
                    Label("自动识别 UTF-8 / GBK 编码与 逗号 / Tab / 分号分隔符", systemImage: "wand.and.stars")
                    Label("默认只读模式防止误改，高级编辑模式支持增量保存", systemImage: "lock.shield")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(16)
                .frame(maxWidth: 480, alignment: .leading)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal)
                .padding(.bottom, 32)
            }
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    session.isShowingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
        }
    }
}
