import SwiftUI
import CSVScopeCore

struct StatsInspectorView: View {
    @Bindable var session: DocumentSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let headers = session.descriptor?.headers, !headers.isEmpty {
                    Section("选择统计列") {
                        Picker("列", selection: Binding(
                            get: { session.selectedStatsColumn ?? 0 },
                            set: { session.inspectColumnStats($0) }
                        )) {
                            ForEach(Array(headers.enumerated()), id: \.offset) { idx, name in
                                Text(name).tag(idx)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                }

                if session.isComputingStats {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                ProgressView()
                                Text("正在流式统计列数据… \(Int(session.statsProgress * 100))%")
                                    .font(.subheadline)
                            }
                            ProgressView(value: session.statsProgress)
                        }
                        .padding(.vertical, 6)
                    }
                } else if let col = session.selectedStatsColumn, let stats = session.columnStatsCache[col] {
                    Section("基础概要") {
                        LabeledContent("推断类型", value: stats.inferredType.displayName)
                        LabeledContent("总行数", value: stats.totalCount.formatted())
                        LabeledContent("非空值", value: stats.nonEmptyCount.formatted())
                        LabeledContent("空值", value: "\(stats.emptyCount.formatted()) (\(emptyPercentage(stats)))")
                        LabeledContent(
                            stats.isDistinctApproximate ? "唯一值（近似 HLL）" : "唯一值（精确）",
                            value: stats.distinctCount.formatted()
                        )
                        if let minV = stats.minValue {
                            LabeledContent("最小值", value: minV)
                        }
                        if let maxV = stats.maxValue {
                            LabeledContent("最大值", value: maxV)
                        }
                    }

                    if let num = stats.numericSummary {
                        Section("数值统计") {
                            LabeledContent("总和", value: formatDouble(num.sum))
                            LabeledContent("平均值", value: formatDouble(num.mean))
                            LabeledContent("标准差", value: formatDouble(num.stdDev))
                            LabeledContent("P50（近似中位数）", value: formatDouble(num.p50))
                            LabeledContent("P95（近似）", value: formatDouble(num.p95))
                            LabeledContent("P99（近似）", value: formatDouble(num.p99))
                        }
                    }

                    if !stats.topValues.isEmpty {
                        Section(stats.isTopValuesApproximate ? "高频值 Top 10（近似）" : "高频值 Top 10") {
                            let maxCount = Double(max(1, stats.topValues.first?.count ?? 1))
                            ForEach(stats.topValues) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(item.value)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(item.count.formatted())
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    GeometryReader { geo in
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(Color.accentColor.opacity(0.65))
                                            .frame(width: geo.size.width * CGFloat(Double(item.count) / maxCount), height: 6)
                                    }
                                    .frame(height: 6)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("选择一列查看统计", systemImage: "chart.bar.xaxis")
                }
            }
            .navigationTitle("列统计")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") {
                        session.isShowingStatsInspector = false
                        dismiss()
                    }
                }
            }
        }
    }

    private func emptyPercentage(_ stats: ColumnStats) -> String {
        guard stats.totalCount > 0 else { return "0%" }
        let pct = Double(stats.emptyCount) / Double(stats.totalCount) * 100
        return String(format: "%.1f%%", pct)
    }

    private func formatDouble(_ v: Double) -> String {
        if v.rounded() == v && abs(v) < 1e12 {
            return String(format: "%.0f", v)
        }
        return String(format: "%.4g", v)
    }
}
