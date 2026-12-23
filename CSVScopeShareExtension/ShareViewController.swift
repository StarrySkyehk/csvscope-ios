import UIKit
import UniformTypeIdentifiers

/// Zero-parse Share Extension handoff controller.
/// Copies incoming CSV/TSV files in small 64 KB chunks to the App Group Inbox so the
/// extension stays far below iOS's ~120 MB extension memory limit, then asks the main
/// app (`csvscope://open?file=...`) to perform streaming indexing.
final class ShareViewController: UIViewController {
    private let appGroupID = "group.com.starrysky.csvscope"
    private let statusLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.text = "正在安全转交至 CSVScope…"
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        view.addSubview(spinner)
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -16),
            statusLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)
        ])

        handleSharedInput()
    }

    private func handleSharedInput() {
        guard let item = extensionContext?.inputItems.first as? NSExtensionItem,
              let attachments = item.attachments else {
            finish(message: "未找到可打开的文件。")
            return
        }

        let targetType = attachments.first {
            $0.hasItemConformingToTypeIdentifier(UTType.commaSeparatedText.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.tabSeparatedText.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }

        guard let provider = targetType else {
            finish(message: "不支持的文件类型。")
            return
        }

        let typeID: String
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            typeID = UTType.fileURL.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.commaSeparatedText.identifier) {
            typeID = UTType.commaSeparatedText.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.tabSeparatedText.identifier) {
            typeID = UTType.tabSeparatedText.identifier
        } else {
            typeID = UTType.plainText.identifier
        }

        provider.loadFileRepresentation(forTypeIdentifier: typeID) { [weak self] url, error in
            guard let self else { return }
            if let error {
                DispatchQueue.main.async {
                    self.finish(message: "读取失败：\(error.localizedDescription)")
                }
                return
            }
            guard let sourceURL = url else {
                DispatchQueue.main.async {
                    self.finish(message: "无法获取文件路径。")
                }
                return
            }

            do {
                let handoffName = try self.streamCopyToInbox(from: sourceURL)
                DispatchQueue.main.async {
                    self.openMainApp(fileName: handoffName)
                }
            } catch {
                DispatchQueue.main.async {
                    self.finish(message: "复制失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func streamCopyToInbox(from sourceURL: URL) throws -> String {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            throw NSError(domain: "CSVScopeShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "App Group 未配置（侧载重签后请直接从「文件」App 打开）"])
        }
        let inbox = container.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)

        let ext = sourceURL.pathExtension.isEmpty ? "csv" : sourceURL.pathExtension
        let safeName = "\(UUID().uuidString.prefix(8))_\(sourceURL.deletingPathExtension().lastPathComponent).\(ext)"
        let destination = inbox.appendingPathComponent(safeName)

        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        let chunkSize = 64 * 1024
        while let data = try input.read(upToCount: chunkSize), !data.isEmpty {
            try output.write(contentsOf: data)
        }
        return safeName
    }

    private func openMainApp(fileName: String) {
        var components = URLComponents()
        components.scheme = "csvscope"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "file", value: fileName)]

        if let url = components.url {
            var responder: UIResponder? = self
            let selector = sel_registerName("openURL:")
            while let current = responder {
                if current.responds(to: selector) {
                    current.perform(selector, with: url)
                    break
                }
                responder = current.next
            }
        }
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func finish(message: String) {
        spinner.stopAnimating()
        statusLabel.text = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
