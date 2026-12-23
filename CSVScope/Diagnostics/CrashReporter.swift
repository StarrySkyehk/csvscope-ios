import Foundation
import UIKit
import Darwin

/// 100% local, zero-network crash & diagnostic logger.
///
/// Captures:
/// 1. Uncaught `NSException` (name, reason, call stack)
/// 2. Fatal POSIX signals (`SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGFPE`, `SIGTRAP`)
///    using async-signal-safe POSIX `open`/`write`/`backtrace_symbols_fd`/`close`
/// 3. Runtime diagnostic breadcrumbs (`session_latest.log`) rotated on each launch so
///    even Jetsam/OOM kills or Swift `fatalError`/overflow traps leave exact context.
public final class CrashReporter: @unchecked Sendable {
    public static let shared = CrashReporter()

    public struct LogEntry: Identifiable, Equatable {
        public let id: String
        public let url: URL
        public let name: String
        public let createdAt: Date
        public let size: Int64
        public let isCrashSignalOrException: Bool
    }

    private let lock = NSLock()
    private let fm = FileManager.default
    private var logsDir: URL
    private var currentSessionLogURL: URL
    private var previousSessionLogURL: URL
    private var markerURL: URL
    private var isInstalled = false
    private(set) var detectedAbnormalPreviousExit = false

    // Async-signal-safe C buffer for POSIX signal handler
    fileprivate static var signalLogPathCString: UnsafeMutablePointer<CChar>?
    fileprivate static var headerCString: UnsafeMutablePointer<CChar>?

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("CrashLogs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.logsDir = dir
        self.currentSessionLogURL = dir.appendingPathComponent("session_latest.log")
        self.previousSessionLogURL = dir.appendingPathComponent("previous_session.log")
        self.markerURL = dir.appendingPathComponent("running.flag")
    }

    public func install() {
        lock.lock()
        defer { lock.unlock() }
        guard !isInstalled else { return }
        isInstalled = true

        // Rotate previous session breadcrumbs
        if fm.fileExists(atPath: currentSessionLogURL.path) {
            try? fm.removeItem(atPath: previousSessionLogURL)
            try? fm.moveItem(at: currentSessionLogURL, to: previousSessionLogURL)
        }

        // Detect unclean previous exit (Jetsam, Swift trap, or signal)
        if fm.fileExists(atPath: markerURL.path) {
            detectedAbnormalPreviousExit = true
        }
        try? Data("running".utf8).write(to: markerURL, options: .atomic)

        // Start fresh session log with device metadata
        let header = Self.buildEnvironmentHeader()
        try? Data((header + "\n--- Session Breadcrumbs ---\n").utf8).write(to: currentSessionLogURL, options: .atomic)

        // Pre-allocate C strings for signal handler (zero allocation inside signal context)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())
        let signalCrashURL = logsDir.appendingPathComponent("crash_\(stamp).log")
        Self.signalLogPathCString = strdup(signalCrashURL.path)
        Self.headerCString = strdup(header + "\n")

        // 1. Uncaught Objective-C / NSException handler
        NSSetUncaughtExceptionHandler { exception in
            CrashReporter.handleUncaughtException(exception)
        }

        // 2. Fatal POSIX signals
        let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP]
        for sig in signals {
            signal(sig, csvScopeSignalHandler)
        }

        recordEventUnlocked("App launched (previous abnormal exit: \(detectedAbnormalPreviousExit))")
    }

    public func markCleanBackgroundOrExit() {
        lock.lock()
        defer { lock.unlock() }
        try? fm.removeItem(atPath: markerURL.path)
        recordEventUnlocked("App transitioned to background / clean pause")
    }

    public func markActive() {
        lock.lock()
        defer { lock.unlock() }
        try? Data("running".utf8).write(to: markerURL, options: .atomic)
        recordEventUnlocked("App became active")
    }

    public func recordEvent(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        recordEventUnlocked(message)
    }

    public func recordError(_ context: String, error: Error) {
        recordEvent("ERROR [\(context)]: \(error.localizedDescription) | \(String(describing: error))")
    }

    private func recordEventUnlocked(_ message: String) {
        let ts = Self.timestampString()
        let line = "[\(ts)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if !fm.fileExists(atPath: currentSessionLogURL.path) {
            fm.createFile(atPath: currentSessionLogURL.path, contents: data)
            return
        }
        if let handle = try? FileHandle(forWritingTo: currentSessionLogURL) {
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            // Keep breadcrumb log bounded under 256 KB
            if size > 256 * 1024 {
                try? handle.truncate(atOffset: 0)
                let note = Data("[truncated older entries]\n".utf8)
                try? handle.write(contentsOf: note)
            }
            try? handle.write(contentsOf: data)
        }
    }

    public func listLogs() -> [LogEntry] {
        guard let urls = try? fm.contentsOfDirectory(
            at: logsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls
            .filter { $0.pathExtension == "log" || $0.pathExtension == "txt" }
            .map { url in
                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let name = url.lastPathComponent
                return LogEntry(
                    id: name,
                    url: url,
                    name: name,
                    createdAt: vals?.contentModificationDate ?? .distantPast,
                    size: Int64(vals?.fileSize ?? 0),
                    isCrashSignalOrException: name.hasPrefix("crash_")
                )
            }
            .sorted {
                if $0.isCrashSignalOrException != $1.isCrashSignalOrException {
                    return $0.isCrashSignalOrException
                }
                return $0.createdAt > $1.createdAt
            }
    }

    public var crashReportCount: Int {
        listLogs().filter(\.isCrashSignalOrException).count
    }

    public func readLog(at url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? "无法读取日志文件"
    }

    /// Generates a single shareable `.txt` diagnostic report containing environment metadata,
    /// all recorded crash dumps, previous-session breadcrumbs, and current-session logs.
    public func exportCombinedReport() throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())
        let outURL = fm.temporaryDirectory.appendingPathComponent("CSVScope_CrashReport_\(stamp).txt")

        var report = ""
        report += "========================================\n"
        report += "CSVScope 崩溃与诊断报告\n"
        report += "导出时间: \(Self.timestampString())\n"
        report += "========================================\n\n"
        report += Self.buildEnvironmentHeader()
        report += "\n上次会话是否异常退出: \(detectedAbnormalPreviousExit ? "是（可能崩溃 / 系统终止 / Jetsam OOM）" : "否")\n"

        let logs = listLogs()
        let crashLogs = logs.filter(\.isCrashSignalOrException)
        report += "崩溃记录文件数: \(crashLogs.count)\n\n"

        if crashLogs.isEmpty && detectedAbnormalPreviousExit {
            report += "[提示] 未捕获到 ObjC 异常或 POSIX 信号，可能为 Swift 运行时陷阱、主线程看门狗或内存超限 (Jetsam)。请查看下方「上次会话日志」。\n\n"
        }

        for entry in crashLogs.prefix(10) {
            report += "----------------------------------------\n"
            report += "崩溃文件: \(entry.name)\n"
            report += "----------------------------------------\n"
            report += readLog(at: entry.url)
            report += "\n\n"
        }

        if fm.fileExists(atPath: previousSessionLogURL.path) {
            report += "----------------------------------------\n"
            report += "上次会话日志 (previous_session.log)\n"
            report += "----------------------------------------\n"
            report += readLog(at: previousSessionLogURL)
            report += "\n\n"
        }

        if fm.fileExists(atPath: currentSessionLogURL.path) {
            report += "----------------------------------------\n"
            report += "当前会话日志 (session_latest.log)\n"
            report += "----------------------------------------\n"
            report += readLog(at: currentSessionLogURL)
            report += "\n"
        }

        try Data(report.utf8).write(to: outURL, options: .atomic)
        return outURL
    }

    public func clearAllLogs() {
        lock.lock()
        defer { lock.unlock() }
        for entry in listLogs() where entry.url != currentSessionLogURL {
            try? fm.removeItem(at: entry.url)
        }
        detectedAbnormalPreviousExit = false
        let header = Self.buildEnvironmentHeader()
        try? Data((header + "\n--- Session Breadcrumbs (Cleared) ---\n").utf8).write(to: currentSessionLogURL, options: .atomic)
    }

    private static func handleUncaughtException(_ exception: NSException) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url = base.appendingPathComponent("CrashLogs", isDirectory: true)
            .appendingPathComponent("crash_exception_\(stamp).log")

        var body = buildEnvironmentHeader()
        body += "\nType: NSException\n"
        body += "Name: \(exception.name.rawValue)\n"
        body += "Reason: \(exception.reason ?? "nil")\n"
        if let info = exception.userInfo {
            body += "UserInfo: \(info)\n"
        }
        body += "\nCall Stack:\n"
        body += exception.callStackSymbols.joined(separator: "\n")
        body += "\n"
        try? Data(body.utf8).write(to: url, options: .atomic)
    }

    private static func buildEnvironmentHeader() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        var sys = utsname()
        uname(&sys)
        let machine = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let memoryMB = currentResidentMemoryMB()
        let totalRAMMB = Double(ProcessInfo.processInfo.physicalMemory) / (1024 * 1024)
        return """
        App: CSVScope \(version) (\(build))
        Device: \(machine)
        iOS: \(osVersion)
        Memory Used: \(String(format: "%.1f", memoryMB)) MB / Total: \(String(format: "%.0f", totalRAMMB)) MB
        Time: \(timestampString())
        """
    }

    private static func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / (1024 * 1024)
    }

    private static func timestampString() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

/// Strictly async-signal-safe C-convention signal handler writing directly via POSIX fd.
private func csvScopeSignalHandler(_ sig: Int32) {
    if let path = CrashReporter.signalLogPathCString {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            if let header = CrashReporter.headerCString {
                _ = Darwin.write(fd, header, strlen(header))
            }
            let sigBanner: StaticString = "\nType: Fatal POSIX Signal\nSignal: "
            sigBanner.withUTF8Buffer { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
            let name: StaticString
            switch sig {
            case SIGABRT: name = "SIGABRT\n"
            case SIGSEGV: name = "SIGSEGV\n"
            case SIGBUS:  name = "SIGBUS\n"
            case SIGILL:  name = "SIGILL\n"
            case SIGFPE:  name = "SIGFPE\n"
            case SIGTRAP: name = "SIGTRAP\n"
            default:      name = "UNKNOWN\n"
            }
            name.withUTF8Buffer { _ = Darwin.write(fd, $0.baseAddress, $0.count) }

            var callstack = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
            let frames = backtrace(&callstack, 64)
            let stackHeader: StaticString = "\nBacktrace:\n"
            stackHeader.withUTF8Buffer { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
            backtrace_symbols_fd(&callstack, frames, fd)
            Darwin.close(fd)
        }
    }
    // Restore default handler and re-raise so iOS records standard crash report too
    signal(sig, SIG_DFL)
    raise(sig)
}
