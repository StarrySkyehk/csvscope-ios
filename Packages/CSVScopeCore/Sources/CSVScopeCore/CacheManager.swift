import Foundation

/// Manages disk sidecar index cache under `Library/Caches/IndexCache` with LRU quota eviction.
public enum CacheManager {
    public static let defaultQuotaBytes: UInt64 = 500 * 1024 * 1024 // 500 MB

    public static var cacheRootURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("IndexCache", isDirectory: true)
    }

    public static var editsRootURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Edits", isDirectory: true)
    }

    public static func cacheDirectory(for fingerprint: String) -> URL {
        cacheRootURL.appendingPathComponent(fingerprint, isDirectory: true)
    }

    public static func walURL(for fingerprint: String) -> URL {
        editsRootURL.appendingPathComponent("\(fingerprint).wal")
    }

    public static func totalCacheSizeBytes() -> UInt64 {
        directorySize(at: cacheRootURL)
    }

    public static func formattedCacheSize() -> String {
        ByteCountFormatter.string(fromByteCount: Int64(totalCacheSizeBytes()), countStyle: .file)
    }

    public static func clearAllCaches() {
        let fm = FileManager.default
        if fm.fileExists(atPath: cacheRootURL.path) {
            try? fm.removeItem(at: cacheRootURL)
        }
        try? fm.createDirectory(at: cacheRootURL, withIntermediateDirectories: true)
    }

    public static func evictIfNeeded(quotaBytes: UInt64 = defaultQuotaBytes) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: cacheRootURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct CacheEntry {
            let url: URL
            let modified: Date
            let size: UInt64
        }

        var items: [CacheEntry] = entries.map { url in
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            return CacheEntry(
                url: url,
                modified: vals?.contentModificationDate ?? .distantPast,
                size: directorySize(at: url)
            )
        }

        var total = items.reduce(UInt64(0)) { $0 + $1.size }
        guard total > quotaBytes else { return }

        items.sort { $0.modified < $1.modified }
        for item in items {
            if total <= quotaBytes { break }
            try? fm.removeItem(at: item.url)
            total = total > item.size ? total - item.size : 0
        }
    }

    private static func directorySize(at url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += UInt64(max(0, size))
            }
        }
        return total
    }
}
