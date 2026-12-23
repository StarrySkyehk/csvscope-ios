# CSVScope iOS 技术设计方案

> 面向 **iPhone / iPad**、支持 **100 万行以上 CSV**、**100% 本地离线处理** 的高性能查看与搜索 App（Swift / SwiftUI + UIKit 虚拟化引擎）。  
> 对应仓库：`StarrySkyehk/csvscope-ios`

---

## 1. 产品目标与核心设计原则

1. **秒开体验**：打开 1M 行（~150–300 MB）CSV 时，先流式解析前 200 行并立即渲染首屏，后台异步构建稀疏行偏移索引。
2. **有界内存（Anti-Jetsam）**：绝不将全量 CSV 文本或全量行数组读入 Swift 堆；运行期仅持有小型缓冲与 LRU 页缓存，索引、筛选、排序结果全部落盘到二进制侧车文件（sidecar files）。
3. **字节级安全流式解析**：利用 UTF-8 与 GBK/GB18030 的编码字节特性，在不全量转码的前提下完成分块扫描与 RFC 4180 引号处理。
4. **SwiftUI 负责交互壳层，UIKit 负责高频网格**：避免纯 SwiftUI `LazyVStack`/`Grid` 在十万行以上出现的掉帧、内存暴涨与滚动条失真。
5. **默认只读 + 增量编辑**：编辑模式采用 Copy-on-Write 补丁日志（WAL），导出时流式合并，不因修改单个单元格而重写数百 MB 原文件。
6. **零网络、纯本地**：不申请网络权限、不集成任何统计/崩溃上报 SDK，附带声明零采集的 `PrivacyInfo.xcprivacy`。

---

## 2. MVP 功能清单（分优先级）

### P0：MVP 必选（首版上线门槛）
| 模块 | 功能点 | 关键说明 |
| :--- | :--- | :--- |
| 文件导入 | 从「文件」App 打开 / 原地访问 | 支持 `fileImporter`、`CFBundleDocumentTypes`、`LSSupportsOpeningDocumentsInPlace`、Security-Scoped Bookmark 最近文件记录 |
| 分享导入 | 系统分享菜单导入 | Share Extension **仅做文件复制/流式转交**到 App Group（规避扩展 120 MB 内存限制），唤醒主 App 打开 |
| 自动识别 | 编码与分隔符自动检测 | 编码：UTF-8（含/不含 BOM）、GBK / GB18030、ASCII（UTF-16LE/BE 作为容错降级）；分隔符：`,` / `\t` / `;`，支持手动覆盖并重新索引 |
| 虚拟化表格 | 流式解析 + 双向虚拟滚动 | 冻结表头 + 可选冻结行号/首列、列宽拖拽/自适应、行号跳转（`⌘J`）、单元格详情弹窗（查看超长文本） |
| 搜索 | 全文搜索 / 按列搜索 / 正则搜索 | 支持大小写敏感开关、匹配高亮、上一个/下一个跳转、首个命中立即跳转并后台持续统计总数 |
| 排序与筛选 | 单列升/降序 + 单/多条件筛选 | 数值/日期/文本类型推断排序；筛选条件：`包含`、`不含`、`等于`、`大于/小于`、`为空/非空`、`正则匹配` |
| 列统计 | 基础统计 + 近似高阶统计 | 总行数、非空/空值数、数值 Min/Max/Mean/StdDev（Welford 在线算法）、近似唯一值（HyperLogLog）、近似 P50/P95/P99（t-digest）、Top-K 高频值（有限基数下） |
| 安全只读 | 默认只读浏览 | 防止误触修改，长按复制单元格/整行 |
| 隐私与缓存 | 纯本地处理 + 缓存管理 | 索引缓存按文件指纹隔离，LRU 配额（默认 500 MB），设置页支持一键清理缓存 |
| 适配与体验 | 深色模式、iPad 分屏、键盘快捷键 | 语义化动态色、iPad `NavigationSplitView` + Stage Manager/Split View、`⌘F` / `⌘G` / `⇧⌘G` / `⌘J` / `⌘O` / `⌘⌥I` 等 |

### P1：高级模式（紧随 MVP 交付）
- **高级编辑模式**（默认关闭，需显式切换）：单元格修改、新增/删除行、撤销/重做、未保存变更列表、流式导出/另存为（保留原编码与换行符 `\r\n` / `\n`）。
- **多列组合排序**与筛选条件保存为预设（Filter Preset）。
- **导出筛选结果**为新的 CSV / TSV 文件（流式写入）。
- **列显示/隐藏与列顺序调整**、**表头切换**（首行是否为表头）。

### P2：后续演进（MVP 不做）
- SQLite + FTS5 可选「深度索引」模式（面向需要反复多条件复杂查询的常驻文件）。
- iPad 外接鼠标悬停/多选导出、快捷指令（App Intents）。
- 大文件对比（Diff）。

> **MVP 非目标（Explicit Non-Goals）**：不做公式计算引擎、不做云同步/网盘直连 SDK、不做 XLSX/Numbers 解析、不在 Share Extension 内解析 CSV。

---

## 3. 系统技术架构

### 3.1 分层与模块划分

推荐采用 **XcodeGen + 本地 Swift Package (`CSVScopeCore`)** 结构。将纯核心引擎独立为 SPM Package，便于在 macOS 和 Linux CI 上直接执行单元测试与基准测试。

```mermaid
flowchart TB
    subgraph UI["App Shell Layer (SwiftUI + UIKit)"]
        App["CSVScopeApp<br/>(Document Open / Scene / Shortcuts)"]
        Split["NavigationSplitView<br/>(Sidebar / Grid / Stats Inspector)"]
        SearchUI["Search & Filter Bar<br/>(Match Nav / Regex / Column Picker)"]
        Grid["VirtualizedGridView<br/>(UIViewRepresentable + UIScrollView Pool)"]
        Ext["ShareExtension<br/>(Zero-Parse Handoff -> App Group)"]
    end

    subgraph VM["Presentation / State Layer"]
        DocSession["DocumentSession (@Observable)<br/>(Generation Cancellation / Edit Mode)"]
        GridDataSrc["GridDataSource<br/>(LRU Row Cache + View Projection)"]
    end

    subgraph Core["CSVScopeCore (Pure Swift Package + POSIX I/O)"]
        Sniff["Encoding & Delimiter Detector<br/>(UTF-8 / GB18030 / , \\t ;)"]
        Reader["ChunkedFileReader<br/>(pread + Sliding Buffer)"]
        Parser["Byte-Level RFC 4180 Parser<br/>(Quote & CRLF State Machine)"]
        Indexer["SparseRowIndexer<br/>(rows.idx Binary Sidecar)"]
        Search["ParallelSearchEngine<br/>(Shard Scan + Byte/Regex Fast Path)"]
        SortFilter["ExternalSort & FilterEngine<br/>(k-way Merge -> order.idx / filter.idx)"]
        Stats["StreamingStatsAccumulator<br/>(Welford / HLL / t-digest)"]
        Edit["DeltaEditStore<br/>(WAL Overlay + Streaming Exporter)"]
    end

    subgraph Disk["Local Storage (Sandbox / No Network)"]
        Raw["Original CSV<br/>(Security-Scoped URL)"]
        Cache["Caches/IndexCache/&lt;fingerprint&gt;/<br/>rows.idx | filter.idx | order.idx | search.idx | stats.json"]
        WAL["Application Support/Edits/&lt;fingerprint&gt;.wal"]
    end

    App --> Split
    Ext --> App
    Split --> Grid
    Split --> SearchUI
    Grid --> GridDataSrc
    SearchUI --> DocSession
    DocSession --> GridDataSrc
    GridDataSrc --> Indexer
    GridDataSrc --> Edit
    DocSession --> Sniff
    DocSession --> Search
    DocSession --> SortFilter
    DocSession --> Stats
    Sniff --> Reader
    Indexer --> Reader
    Indexer --> Parser
    Search --> Reader
    Search --> Parser
    SortFilter --> Reader
    SortFilter --> Parser
    Stats --> Reader
    Stats --> Parser
    Reader --> Raw
    Indexer --> Cache
    Search --> Cache
    SortFilter --> Cache
    Stats --> Cache
    Edit --> WAL
    Edit --> Raw
```

### 3.2 关键技术决策与避坑要点

#### (1) 编码检测与字节级扫描安全性
- **UTF-8 / ASCII**：ASCII 分隔符（`0x2C` `,`、`0x09` `\t`、`0x3B` `;`、`0x22` `"`、`0x0A` `\n`、`0x0D` `\r`）永不出现在多字节续字节（`0x80–0xBF`）中。
- **GBK / GB18030**：双字节尾字节范围是 `0x40–0xFE`（排除 `0x7F`），四字节序列字节为 `0x81–0xFE` 与 `0x30–0x39`。上述 6 个结构性字节全部 `< 0x40` 且不在 `0x30–0x39` 内，**绝不会与 GBK/GB18030 多字节内部冲突**。
  - 因此，分块扫描与行切分可以直接在 `UnsafeRawBufferPointer` 上做字节级状态机解析（速度可达 GB/s 级别），仅在**渲染可见行**或**执行正则/大小写不敏感匹配**时才按需解码为 `String`（GBK 使用 `CFStringConvertEncodingToNSStringEncoding(.GB_18030_2000)`）。
- **编码嗅探策略**（读取前 64 KB）：
  1. 检查 BOM（`EF BB BF` → UTF-8 BOM；`FF FE` / `FE FF` → UTF-16LE/BE，提示或后台流式转码为 UTF-8 缓存）。
  2. 运行严格 UTF-8 字节状态机（允许末尾最多 3 字节被截断）：合法且含非 ASCII → `UTF-8`；纯 ASCII → 暂标 `ASCII`（后续索引遇到非 ASCII 再确认升级，或允许用户切换）。
  3. 若 UTF-8 非法，校验 GB18030/GBK 合法字节对占比并尝试解码，统计乱码率（`U+FFFD` 比例）与常用中文字符频次 → `GB18030`。
- **分隔符嗅探策略**：对前 64 KB 在 RFC 4180 引号感知状态下分别统计 `,` / `\t` / `;` 在前 50 行中的列数众数与方差；列数 `> 1` 且一致性最高者胜出，用户可随时在工具栏手动切换。

#### (2) I/O 与索引方案：为什么选「原始 CSV + `rows.idx`」而不是全量导入 SQLite？
| 方案 | 1M 行打开速度 | 磁盘额外占用 | 随机行访问 | 排序/筛选 | 结论 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **全量导入 Swift 数组** | OOM / Jetsam | 0 | O(1) | 快 | ❌ 不可行 |
| **全量导入 SQLite** | 10–30 秒 | **2x–4x**（300MB→1GB） | O(log N) | 强 | ❌ 违背秒开与低空间要求 |
| **原始 CSV (`pread`) + 稀疏二进制索引 (`rows.idx`) + 按需外部归并排序** | **< 200ms 首屏，1–3s 全量索引** | **~0.03x**（1M 行约 4–8 MB） | **O(1)** | 外部归并 2–6s | ✅ **MVP 最佳方案** |

- 备注：对超大文件避免直接无限制 `mmap` 整个文件引发内核页表/内存抖动；采用 **POSIX `open` + `pread` + 1 MB 流式读缓冲 + 256 行 LRU 解码行缓存**。对 `rows.idx` 则因体积小（1M 行仅 4–8 MB），可用按页 `pread` 或只读 `mmap`。

#### (3) 首屏异步流水线（打开流程）
```mermaid
sequenceDiagram
    participant User
    participant App as DocumentSession
    participant Engine as CSVScopeCore
    participant Grid as VirtualizedGridView

    User->>App: 选择/分享 CSV 文件
    App->>Engine: 1. 读取前 64KB (嗅探编码 + 分隔符 + 表头)
    Engine-->>App: FileHeader + 前 200 行数据 (< 100ms)
    App->>Grid: 立即渲染首屏 (只读，进度条提示索引中)
    App->>Engine: 2. 后台流式扫描构建 rows.idx (分块 1MB)
    loop 每完成 50,000 行
        Engine-->>App: 更新 totalRows & 进度百分比
        App-->>Grid: 平滑更新滚动条逻辑范围 (保持当前视口锚点)
    end
    Engine-->>App: 3. 索引完成 (写入 cache manifest)
```

#### (4) 虚拟化 2D 表格与滚动坐标系重映射
- 为什么不用 SwiftUI `List` / `LazyVStack`？百万行下 `List` 布局树与 diff 开销过高，且无法稳定支持双向同步冻结表头/首列。
- 采用 **`UIViewRepresentable` 封装自定义 `UIScrollView` 虚拟化画布**：
  - 仅实例化可视区域 + 上下各 3 行、左右各 2 列的单元格复用池（iPhone 上常驻 ~60–120 个 `UILabel`/CoreText 视图，内存 < 5 MB）。
  - **超大高度精度保护**：1,000,000 行 × 36 pt = 36,000,000 pt，直接设为 `UIScrollView.contentSize.height` 在部分 iOS 版本会出现 Core Animation 偏移抖动或惯性滚动失真。因此采用 **逻辑坐标 ↔ 物理窗口映射（Virtual Scroll Windowing）**：当总高度超过阈值（如 `8,000,000 pt`）时，内部按比例映射或分页重定基（rebasing `contentOffset`），同时提供精确的自定义快速滚动指示器（拖拽实时显示 `行号 / 总行数`）。
  - **行号/表头联动**：列头 View 与左侧行号 Gutter View 与主视口共享 offset，零延迟同步。

#### (5) 1M 行搜索、排序、筛选策略
- **搜索**：
  - 基于 `rows.idx` 按行对齐切分 Shard（每 Shard ~50,000 行），使用 Swift `TaskGroup` 并发扫描（受 `activeProcessorCount` 限制并控制总内存 < 16 MB）。
  - **快路径**：字面量且大小写敏感搜索时，将关键词预先编码为文件原始编码（UTF-8 或 GBK），直接在 raw bytes 上扫描（比转成 `String` 快 5–10 倍）。
  - **正则与忽略大小写**：逐行/小块解码为 `String` 后匹配；使用 **Swift `Regex`（带超时/取消检查）或限定最大回溯的 `NSRegularExpression`**，防止恶意/低效正则（ReDoS）卡死 CPU；每次输入变更递增 `searchGeneration` 并取消旧任务。
  - **结果落盘**：命中记录写入 `search_hits.idx`（`UInt32 rowIndex` + `UInt16 colIndex`），支持百万级命中不爆内存；命中 #1 出现即触发首屏跳转与高亮。
- **筛选**：
  - 流式扫描生成 **行可见性索引** `filter.idx`（若命中比例高可用 Bitset，1M 行仅 **125 KB**；展示层用 `UInt32` 密集数组映射，上限 4 MB）。
- **排序**：
  - 仅在用户点击列头排序时懒启动：执行 **外部归并排序（External Merge Sort）**。
  - 每次读取 `50,000` 行，提取 `(typedSortKey, rowIndex: UInt32)`（数值列用 `Double`、日期列用 `Int64` 时间戳、文本列用归一化前缀字节 + tie-break 原文），内存排序后将有序 run 写入临时文件，最后执行 k-路归并输出 `order.idx`（1M 行仅 **4 MB**）。
  - 峰值内存严格控制在 `< 32 MB`；支持随时取消且不影响当前视图。
  - **视图投影公式**：`physicalRow(displayIndex) = filterAndOrderMap[displayIndex]`；未排序未筛选时为恒等映射 `displayIndex`。

#### (6) 统计引擎
- 单遍流式扫描目标列：
  - 计数 / 空值率：`Int64`
  - 数值型 Min / Max / Sum / Mean / Variance：**Welford 在线算法**（数值稳定、O(1) 内存）
  - 近似唯一值（Cardinality）：**HyperLogLog（16 KB，误差 ~0.8%）**
  - 近似分位数（P50 / P95 / P99）：**t-digest**（内存 < 64 KB）
  - 高频值 Top-10：字典上限 10,000 个不同值；超限时自动切换为 **Space-Saving** 近似算法并标注「近似」徽标。
- 支持一键取消，计算结果按列缓存至 `stats.json`。

#### (7) Share Extension 120 MB 安全策略
- iOS Share Extension 进程硬内存上限约为 **120 MB**，直接解析大 CSV 会被系统立即终止。
- 扩展内仅做 **流式拷贝（64 KB 缓冲区）** 到 `App Group Container/Inbox/<uuid>.csv`（或接收 URL），随后通过 URL Scheme / 提示「打开 CSVScope 查看」交由主 App 索引。

---

## 4. 核心数据模型与磁盘格式

### 4.1 Swift 内存模型（精简核心结构）

```swift
// 1. 文件元信息与编码配置
public enum DetectedEncoding: String, Codable, Sendable {
    case utf8, utf8BOM, ascii, gb18030, utf16LE, utf16BE
}

public enum CSVDelimiter: UInt8, Codable, Sendable, CaseIterable {
    case comma = 0x2C      // ','
    case tab = 0x09        // '\t'
    case semicolon = 0x3B  // ';'
}

public struct CSVDocumentDescriptor: Codable, Sendable, Identifiable {
    public let id: String               // 文件指纹: SHA256(size + mtime + first64KB + last64KB)
    public let displayName: String
    public let fileSize: UInt64
    public let bookmarkData: Data?      // Security-Scoped Bookmark
    public let encoding: DetectedEncoding
    public let delimiter: CSVDelimiter
    public let hasHeader: Bool
    public let lineEnding: LineEnding // .lf / .crlf / .cr / .mixed
    public let headers: [String]
    public let columnCount: Int
    public let totalDataRows: UInt64
    public let isIndexComplete: Bool
}

// 2. 索引查询与搜索命中
public struct SearchQuery: Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case literal, regex
    }
    public var text: String
    public var mode: Mode = .literal
    public var caseSensitive: Bool = false
    public var columnIndex: Int? = nil  // nil = 全文搜索
}

public struct SearchHit: Equatable, Sendable {
    public let rawRowIndex: UInt32
    public let columnIndex: UInt16     // 0xFFFF 表示跨列或整行命中
    public let matchStartUTF16: UInt16  // 可见渲染时精确高亮用（超长行按需重算）
    public let matchLengthUTF16: UInt16
}

// 3. 排序与筛选
public enum ColumnDataType: String, Codable, Sendable {
    case text, number, date, boolean
}

public struct SortSpec: Equatable, Sendable {
    public let columnIndex: Int
    public let ascending: Bool
    public let inferredType: ColumnDataType
}

public struct FilterCondition: Identifiable, Codable, Equatable, Sendable {
    public enum Operator: String, Codable, Sendable {
        case contains, notContains, equals, notEquals
        case greaterThan, lessThan, isEmpty, isNotEmpty, regex
    }
    public var id: UUID = UUID()
    public var columnIndex: Int
    public var op: Operator
    public var value: String
    public var caseSensitive: Bool = false
}

// 4. 列统计快照
public struct ColumnStats: Codable, Sendable {
    public let columnIndex: Int
    public let inferredType: ColumnDataType
    public let totalCount: UInt64
    public let nonEmptyCount: UInt64
    public let emptyCount: UInt64
    public let distinctCount: UInt64
    public let isDistinctApproximate: Bool
    public let minValue: String?
    public let maxValue: String?
    public let numericSummary: NumericSummary? // mean, stdDev, sum, p50, p95, p99
    public let topValues: [ValueFrequency]
}

// 5. 高级模式 Copy-on-Write 编辑补丁
public struct CellEditKey: Hashable, Codable, Sendable {
    public let rawRowIndex: UInt64
    public let columnIndex: Int
}

public enum EditOperation: Codable, Sendable {
    case updateCell(row: UInt64, col: Int, oldValue: String?, newValue: String)
    case deleteRow(row: UInt64)
    case appendRow(tempID: UInt64, values: [String])
}
```

### 4.2 磁盘二进制侧车文件布局

保存在 `Library/Caches/IndexCache/<fileFingerprint>/`（可安全重建，不纳入 iCloud 备份）：

| 文件名 | 二进制布局 | 1M 行预估体积 | 用途 |
| :--- | :--- | :--- | :--- |
| `manifest.json` | JSON (`CSVDocumentDescriptor` + format version) | < 4 KB | 索引校验、恢复上次编码/分隔符选择 |
| `rows.idx` | 32-byte Header（magic `"CSVR"`、version、rowCount、flags）+ 紧凑分块偏移表（每 64 行：8-byte `baseOffset` + 64 × 4-byte `relativeDelta`；若单块 > 4 GB 则回退为 8-byte 绝对偏移） | **~4.1 MB** | O(1) 随机定位任意行的字节起止范围 `[start, end)` |
| `filter.idx` | 16-byte Header + `UInt32[]` 满足条件的 `rawRowIndex` | ≤ 4 MB | 筛选视图投影 |
| `order.idx` | 16-byte Header + `SortSpec` 摘要 + `UInt32[]` 排序后的 `rawRowIndex` | 4 MB | 排序视图投影 |
| `search_hits.idx` | 16-byte Header + `PackedHit[]`（`UInt32 rawRow` + `UInt16 colIndex`） | 6 bytes × 命中数 | 百万命中不爆内存，支持 O(1) 上/下一个跳转 |
| `stats.json` | `[Int: ColumnStats]` | < 50 KB | 统计面板秒开缓存 |
| `edits.wal`（位于 `Application Support/Edits/`） | Append-only JSONL 或 SQLite（仅存变更） | 随编辑量增长 | 高级编辑模式持久化、支持撤销与崩溃恢复 |

> **关键约束**：文件指纹改变（大小/mtime/首尾 64KB 变化）时自动判定索引失效，提示重新索引并保留/提示清理旧的 `edits.wal`。

---

## 5. 性能验收标准（Performance SLA）

### 测试基准数据集与设备
- **基准设备（中端下限）**：iPhone 13（A15，4 GB RAM，iOS 17+）；**压测设备**：iPhone 15 Pro（8 GB RAM） / iPad Air M1。
- **数据集 A（核心验收）**：1,000,000 行 × 20 列，UTF-8，约 180 MB（含引号、转义逗号、少量多行字段）。
- **数据集 B（中文编码）**：1,000,000 行 × 15 列，GB18030/GBK，约 160 MB。
- **数据集 C（极限压测）**：3,000,000 行 × 12 列，UTF-8，约 450 MB。

### 量化验收指标
| 指标项 | 数据集 A/B（1M 行）目标 | 极限压测 C（3M 行）目标 | 测量方式 |
| :--- | :--- | :--- | :--- |
| 首屏可交互时间（TTFR） | **≤ 300 ms**（含编码与分隔符自动识别） | ≤ 400 ms | 从文件 URL 传入到前 20 行渲染完成 |
| 后台全量索引构建 | **≤ 3.5 s**（UTF-8）/ **≤ 5.0 s**（GBK） | ≤ 12 s | `rows.idx` 落盘完成（Release 构建） |
| 峰值内存占用（索引 + 浏览） | **≤ 80 MB**（含 UIKit 视图与行缓存） | ≤ 100 MB | Instruments Allocations / VM Tracker |
| 峰值内存占用（排序/统计） | **≤ 120 MB** | ≤ 150 MB | 外部归并排序期间 |
| 表格滚动帧率 | **≥ 58 fps**（ProMotion 设备 ≥ 110 fps） | ≥ 55 fps | Instruments Core Animation |
| 随机跳转任意行（`⌘J`） | **≤ 50 ms** | ≤ 80 ms | 跳转到第 850,000 行并完成渲染 |
| 首个匹配命中返回时间 | **≤ 150 ms**（高频词） | ≤ 300 ms | 并发扫描直到 hit #1 渲染高亮 |
| 全量字面量搜索耗时 | **≤ 2.5 s**（大小写敏感）/ **≤ 6.0 s**（忽略大小写） | ≤ 10 s | 全文件 1M 行扫描完成 |
| 全量正则搜索耗时 | **≤ 12 s**（常规正则，可随时取消） | ≤ 35 s | 例如 `^ERR-\d{4,}$` |
| 单列外部归并排序耗时 | **≤ 6 s**（数值）/ **≤ 10 s**（文本） | ≤ 25 s | 生成 `order.idx` 并刷新首屏 |
| 单列统计耗时 | **≤ 3 s**（单列流式扫描） | ≤ 10 s | 含 Welford + HLL + t-digest |
| 崩溃率 / Jetsam 终止 | **0 次** | **0 次** | 连续切换打开/搜索/排序 20 次 |

---

## 6. 分阶段开发计划

| 阶段 | 目标与交付物 | 预计工期 | 退出门槛（Exit Criteria） |
| :--- | :--- | :--- | :--- |
| **Phase 0：工程脚手架与 CI** | 创建 `project.yml`（XcodeGen）、`CSVScopeCore` SPM 包、主 App + Share Extension 骨架、GitHub Actions `macos-15` 编译未签名 `.ipa` 工作流 | 2–3 天 | CI 自动绿灯产出 `CSVScope-unsigned.ipa` 与单测报告 |
| **Phase 1：核心解析与索引引擎** | 实现 `ChunkedFileReader`、`EncodingDetector`（UTF-8/GBK）、`DelimiterDetector`、字节级 RFC 4180 Parser、`rows.idx` 生成与 O(1) 读取 | 1 周 | 在 1M 行生成夹具上单测 100% 通过，覆盖引号换行、GBK 双/四字节边界、损坏尾部行 |
| **Phase 2：虚拟化表格与文件导入** | UIKit `VirtualizedGridView`（双向复用、冻结表头/行号、虚拟滚动重映射）、Files 导入 + Bookmark、Share Extension Handoff、深色模式、行跳转与单元格详情 | 1.5–2 周 | iPhone 实机 1M 行 CSV < 300ms 首屏、稳定 60fps 滚动、内存 < 80 MB |
| **Phase 3：搜索、筛选、排序与统计** | 并发搜索（字面量快路径/按列/正则/高亮/上&下跳转）、筛选位图/索引、外部归并排序、Welford/HLL/t-digest 列统计侧边栏 | 2 周 | 全部性能 SLA 达标，支持任意阶段无卡顿取消 |
| **Phase 4：iPad 体验、快捷键与高级编辑** | iPad `NavigationSplitView` + Split View/Stage Manager、完整键盘快捷键、Copy-on-Write 编辑模式（`edits.wal`）、流式导出、缓存管理与 `PrivacyInfo.xcprivacy` | 1.5 周 | 外接键盘全流程可操作；编辑 100 处并导出后与预期逐字节一致 |
| **Phase 5：压测、边界打磨与发布** | 真实脏数据（BOM、混合换行、超长行 100KB+、非标准引号）回归测试、Instruments 内存/耗电调优、签名构建（可选 TestFlight）与 README/用户手册 | 1 周 | 1M/3M 压测零 Jetsam、零已知严重缺陷 |

> **总计估算**：约 7–8 周（单人全职；若先交付 MVP P0 仅需约 4–5 周）。

---

## 7. GitHub Actions macOS CI 构建方案（未签名 `.ipa`）

由于当前环境为 Linux，无法直接运行 Xcode 签名打包，采用 **XcodeGen + GitHub Actions `macos-15`** 是最稳定可复现的路径：

1. **为什么使用 XcodeGen (`project.yml`)？**  
   避免手工维护易冲突的 `.xcodeproj/project.pbxproj`，所有 Target（`CSVScope`、`CSVScopeShareExtension`、`CSVScopeTests`）、Entitlements（App Group）、`Info.plist`（文档类型支持）均以声明式 YAML 管理。
2. **CI 双 Job 流水线设计（`.github/workflows/ios-build.yml`）**：
   - **`core-tests`（Linux 或 macOS）**：运行 `swift test --package-path Packages/CSVScopeCore`，快速验证解析、编码检测、搜索、外部排序与统计逻辑。
   - **`build-ipa`（`macos-15`）**：
     1. `brew install xcodegen` → `xcodegen generate`
     2. `xcodebuild archive -scheme CSVScope -destination "generic/platform=iOS" -configuration Release -archivePath build/CSVScope.xcarchive CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""`
     3. 提取 `build/CSVScope.xcarchive/Products/Applications/CSVScope.app` 放入 `Payload/`
     4. `zip -r CSVScope-unsigned.ipa Payload`
     5. `actions/upload-artifact@v4` 上传 `.ipa` 供下载（可用于 AltStore / Sideloadly / TrollStore 重签安装）。
   - **可选签名扩展**：后续若配置 Apple Developer 证书 Secrets（`BUILD_CERTIFICATE_BASE64`、`P12_PASSWORD`、`PROVISIONING_PROFILE_BASE64`），可新增 `workflow_dispatch` Job 生成签名 `.ipa` 并上传 TestFlight。

> **注意事项**：未签名 `.ipa` 在真机安装时，App Group ID（如 `group.com.starrysky.csvscope`）与 Bundle ID 需由重签工具按个人证书自动映射；因此代码内应通过统一配置读取 Group ID 或在无法访问 App Group 时平滑降级为 URL 传入主 App。

---

## 8. 风险与应对清单

| 风险 | 影响 | 缓解措施 |
| :--- | :--- | :--- |
| iOS Jetsam 内存终止 | App 直接闪退 | `pread` 分块 + 紧凑磁盘索引 + 外部归并排序 + Instruments 自动化内存阈值监控 |
| 脏 CSV（未闭合引号、混合 `\r\n`/`\n`） | 解析错列或死循环 | 解析器内置状态机上限（单字段硬上限 e.g. 2 MB，超限自动截断标记警告），并提供「宽松模式」开关 |
| 超长单行（如内嵌 JSON 500 KB） | 单元格布局卡顿 | 表格渲染仅取前 256–512 字符做摘要截断，点击单元格弹出详情视图分页/懒加载全文 |
| 恶意/复杂正则表达式（ReDoS） | 搜索线程卡死 | 支持协作式取消标志；`NSRegularExpression` 放在独立工作队列并设置行级/总超时保护，超时提示用户简化正则 |
| Share Extension 超 120 MB 被杀 | 分享大文件失败 | 扩展内零解析、仅 64 KB 流式拷贝到 Inbox |
| `UIScrollView` 极大 `contentSize` 抖动 | 百万行底部滑动异常 | 采用虚拟滚动窗口坐标重映射（超过 8M pt 自动缩放/重定基）+ 自定义行号滑块 |

---

## 9. 下一步确认项

在你确认以下偏好后，我可以直接在仓库 `StarrySkyehk/csvscope-ios` 中落地 **Phase 0**（提交设计文档 + `project.yml` + `CSVScopeCore` 包骨架 + App/Share Extension 最小工程 + GitHub Actions `macos-15` 构建 `.ipa` 工作流）：

1. **最低 iOS 版本**：建议 **iOS 17.0+**（可使用 `@Observable`、现代 SwiftUI API 与新版 Swift Regex），还是需要兼容 iOS 16？
2. **Bundle ID 与 App Group 前缀**：暂定 `com.starrysky.csvscope` / `group.com.starrysky.csvscope`，是否需要调整？
3. **打包目标**：先按**未签名 `.ipa`**（供侧载重签）配置 GitHub Actions，是否需要预留 TestFlight 签名步骤？
4. **开发推进方式**：是否先只落地设计文档，还是直接启动 Phase 0 脚手架并推送触发首次 GitHub CI 构建？
