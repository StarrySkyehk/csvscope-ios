import Foundation
import CryptoKit
import Darwin

/// Thread-safe POSIX read-only random-access file reader backed by `pread`.
/// Keeps memory bounded by avoiding unbounded `mmap` growth on very large CSV files.
public final class ChunkedFileReader: @unchecked Sendable {
    public let url: URL
    public let fileSize: UInt64
    private let fd: Int32
    private var isClosed = false
    private let lock = NSLock()

    public init(url: URL) throws {
        self.url = url
        let path = url.path
        let descriptor = path.withCString { Darwin.open($0, O_RDONLY) }
        guard descriptor >= 0 else {
            throw CSVScopeError.cannotOpenFile(path)
        }
        self.fd = descriptor

        var st = stat()
        guard fstat(descriptor, &st) == 0 else {
            Darwin.close(descriptor)
            throw CSVScopeError.readFailed(errno)
        }
        self.fileSize = UInt64(max(0, st.st_size))
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if !isClosed {
            Darwin.close(fd)
            isClosed = true
        }
    }

    /// Reads up to `length` bytes starting at `offset` using `pread`.
    public func read(offset: UInt64, length: Int) throws -> Data {
        guard length > 0, offset < fileSize else { return Data() }
        let clamped = Int(min(UInt64(length), fileSize - offset))
        var data = Data(count: clamped)
        let bytesRead = try data.withUnsafeMutableBytes { buf -> Int in
            guard let base = buf.baseAddress else { return 0 }
            return try readInto(buffer: base, offset: offset, length: clamped)
        }
        if bytesRead < clamped {
            data.removeSubrange(bytesRead..<clamped)
        }
        return data
    }

    /// Reads exact byte range `[start, end)` from file.
    public func readRange(_ range: ByteRange) throws -> Data {
        guard range.end > range.start else { return Data() }
        return try read(offset: range.start, length: range.length)
    }

    /// Low-level `pread` loop handling partial reads and `EINTR`.
    public func readInto(buffer: UnsafeMutableRawPointer, offset: UInt64, length: Int) throws -> Int {
        var total = 0
        while total < length {
            let n = pread(fd, buffer.advanced(by: total), length - total, off_t(offset + UInt64(total)))
            if n > 0 {
                total += n
            } else if n == 0 {
                break // EOF
            } else if errno == EINTR {
                continue
            } else {
                throw CSVScopeError.readFailed(errno)
            }
        }
        return total
    }

    /// Computes a fast, stable fingerprint from size + first 64 KB + last 64 KB.
    /// Avoids reading the entire multi-hundred-MB file just to validate cache identity.
    public func computeFingerprint() throws -> String {
        var hasher = SHA256()
        var sizeBE = fileSize.bigEndian
        withUnsafeBytes(of: &sizeBE) { hasher.update(bufferPointer: $0) }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let modDate = attrs[.modificationDate] as? Date {
            var mtime = Int64(modDate.timeIntervalSince1970 * 1000).bigEndian
            withUnsafeBytes(of: &mtime) { hasher.update(bufferPointer: $0) }
        }

        let sampleSize = 65_536
        let head = try read(offset: 0, length: sampleSize)
        hasher.update(data: head)

        if fileSize > UInt64(sampleSize) {
            let tailOffset = fileSize - UInt64(sampleSize)
            let tail = try read(offset: tailOffset, length: sampleSize)
            hasher.update(data: tail)
        }

        let digest = hasher.finalize()
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
