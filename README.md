# CSVScope iOS

面向 **iPhone / iPad**、支持 **100 万行以上 CSV**、**100% 本地离线处理**的高性能查看与搜索 App（Swift / SwiftUI + UIKit 虚拟化网格）。

> 完整技术架构、数据模型、性能验收标准与开发计划见 [docs/DESIGN.md](docs/DESIGN.md)。

## 核心特性

- **秒开百万行 CSV**：POSIX `pread` 分块读取 + 紧凑二进制行偏移索引（`rows.idx`，100 万行仅 ~4.1 MB），绝不一次性加载全量数据到内存。
- **自动编码与分隔符识别**：支持 UTF-8（含/不含 BOM）、ASCII、GBK / GB18030（UTF-16LE/BE 自动回退）以及逗号 / Tab / 分号分隔符，支持手动切换并重建索引。
- **双向虚拟化 2D 表格**：UIKit `UIScrollView` 复用池 + 冻结表头与行号 + 超大高度虚拟滚动坐标重映射 + 快速行号滑块。
- **高性能搜索**：全文 / 按列 / 正则搜索、大小写敏感开关、匹配高亮、首个命中立即跳转、上/下一个跳转、后台流式结果落盘。
- **排序与筛选**：按列外部归并排序（数值 / 日期 / 文本，内存严格有界）与多条件流式筛选。
- **列统计**：在线 Welford 均值/标准差、HyperLogLog 近似唯一值、近似分位数（P50 / P95 / P99）与 Top-K 高频值。
- **默认只读 + 高级编辑模式**：编辑采用 Copy-on-Write 补丁日志（WAL），导出时流式合并，保留原编码与换行符。
- **系统集成与隐私**：从「文件」App 原地打开 / 分享菜单导入（Share Extension 零解析流式转交，规避 120 MB 内存限制）、深色模式、iPad 分屏与外接键盘快捷键、零网络权限（`PrivacyInfo.xcprivacy`）。

## 键盘快捷键（iPad / 外接键盘）

| 快捷键 | 功能 |
| :--- | :--- |
| `⌘O` | 打开 CSV 文件 |
| `⌘F` | 打开/聚焦搜索栏 |
| `⌘G` / `⇧⌘G` | 下一个 / 上一个匹配 |
| `⌘J` | 跳转到指定行 |
| `⌘⇧F` | 打开筛选器 |
| `⌘⌥I` | 显示/隐藏列统计面板 |
| `⌘⇧E` | 切换高级编辑模式 |
| `⌘S` | 导出当前视图/保存编辑 |

## GitHub Actions CI 构建 IPA

仓库配置了 `.github/workflows/ios-build.yml`：

1. 运行 `CSVScopeCore` 单元测试（`swift test`）。
2. 使用 **XcodeGen** 生成 `.xcodeproj`，在 `macos-latest` 上编译 Release 归档并打包未签名 `CSVScope-unsigned.ipa`。
3. 在 GitHub 仓库的 **Actions** 页面下载产物 `CSVScope-unsigned-ipa`（可使用 AltStore / Sideloadly / TrollStore 重签安装）。

## 本地开发（macOS）

```bash
brew install xcodegen
xcodegen generate
open CSVScope.xcodeproj
```

仅运行核心引擎测试：

```bash
swift test --package-path Packages/CSVScopeCore
```