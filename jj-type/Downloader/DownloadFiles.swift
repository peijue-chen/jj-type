//
//  DownloadFiles.swift
//  jj-type
//
//  File-system side of the download engine: the pwrite sink (preallocated
//  `.part` file), atomic control-file persistence, piece geometry and file
//  naming helpers.
//

import Darwin
import Foundation

/// Thread-safe counter shared between URLSession delegate queues and the
/// engine actor (progress sampling must not hop the actor per chunk).
nonisolated final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64

    init(_ value: Int64 = 0) {
        self.value = value
    }

    var current: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func add(_ amount: Int64) {
        lock.lock()
        value += amount
        lock.unlock()
    }

    func set(_ newValue: Int64) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

/// Offset-addressed writer over one preallocated `.part` file. Concurrent
/// `pwrite` calls from several connections are safe (distinct offsets); the
/// lock only guards the close flag so a late chunk never writes to a closed fd.
nonisolated final class DownloadSink: @unchecked Sendable {
    let partURL: URL
    let totalBytes: Int64

    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    /// Creates (or truncates) the part file and preallocates its final size.
    init(createAt url: URL, totalBytes: Int64) throws {
        self.partURL = url
        self.totalBytes = totalBytes

        let handle = open(url.path, O_WRONLY | O_CREAT, 0o644)
        guard handle >= 0 else {
            throw DownloadError.fileSystem("无法创建临时文件：\(String(cString: strerror(errno)))")
        }
        if ftruncate(handle, 0) != 0 || ftruncate(handle, off_t(totalBytes)) != 0 {
            Darwin.close(handle)
            throw DownloadError.fileSystem("无法预分配文件空间")
        }
        // Best effort: contiguous allocation reduces fragmentation; sparse
        // fallback is perfectly valid when the disk is tight.
        var store = fstore_t()
        store.fst_flags = UInt32(F_ALLOCATECONTIG)
        store.fst_posmode = F_PEOFPOSMODE
        store.fst_offset = 0
        store.fst_length = off_t(totalBytes)
        if fcntl(handle, F_PREALLOCATE, &store) == -1 {
            store.fst_flags = UInt32(F_ALLOCATEALL)
            _ = fcntl(handle, F_PREALLOCATE, &store)
        }
        self.fd = handle
    }

    /// Reopens an existing part file for resume; the size must already match.
    init(resumeAt url: URL, totalBytes: Int64) throws {
        self.partURL = url
        self.totalBytes = totalBytes

        let handle = open(url.path, O_WRONLY)
        guard handle >= 0 else {
            throw DownloadError.fileSystem("无法打开临时文件")
        }
        var info = stat()
        if fstat(handle, &info) != 0 || info.st_size != off_t(totalBytes) {
            Darwin.close(handle)
            throw DownloadError.incompleteData
        }
        self.fd = handle
    }

    func write(_ data: Data, at offset: Int64) throws {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            throw DownloadError.fileSystem("临时文件已关闭")
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let result = pwrite(fd,
                                    base.advanced(by: written),
                                    raw.count - written,
                                    off_t(offset) + off_t(written))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw DownloadError.fileSystem("写入失败：\(String(cString: strerror(errno)))")
                }
                written += result
            }
        }
    }

    func close() {
        lock.lock()
        if !closed {
            closed = true
            Darwin.close(fd)
        }
        lock.unlock()
    }

    deinit {
        close()
    }
}

nonisolated enum DownloadFiles {

    // MARK: - Geometry

    /// 2 MB–16 MB, aiming for ~4 pieces per connection so a slow connection
    /// cannot own a large tail. Small files collapse to one piece.
    static func pieceSize(totalBytes: Int64, connections: Int) -> Int64 {
        let clamped = max(1, min(connections, 8))
        let target = totalBytes / Int64(clamped * 4)
        return min(max(target, 2 * 1024 * 1024), 16 * 1024 * 1024)
    }

    static func pieceLength(index: Int, pieceSize: Int64, totalBytes: Int64) -> Int64 {
        let start = Int64(index) * pieceSize
        return max(0, min(pieceSize, totalBytes - start))
    }

    static func completedBytes(pieces: PieceBitfield, pieceSize: Int64, totalBytes: Int64) -> Int64 {
        guard pieceSize > 0 else { return 0 }
        var sum: Int64 = 0
        for index in 0..<pieces.count where pieces.isComplete(index) {
            sum += pieceLength(index: index, pieceSize: pieceSize, totalBytes: totalBytes)
        }
        return sum
    }

    // MARK: - Control file

    static func loadControl(from url: URL) -> DownloadControlFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DownloadControlFile.self, from: data)
    }

    static func saveControl(_ control: DownloadControlFile, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(control)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Naming

    static func sanitizedName(_ raw: String, fallback: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.replacingOccurrences(of: "/", with: "_")
                   .replacingOccurrences(of: ":", with: "_")
        if name.isEmpty || name == "." || name == ".." {
            name = fallback
        }
        if name.count > 180 {
            name = String(name.prefix(180))
        }
        return name
    }

    static func uniqueFileName(_ fileName: String, in directory: URL) -> String {
        uniqueFileURL(in: directory, fileName: fileName).lastPathComponent
    }

    static func uniqueFileURL(in directory: URL, fileName: String) -> URL {
        var candidate = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            return candidate
        }
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var counter = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
    }

    static func fileName(disposition: String?, url: URL) -> String {
        if let disposition, let parsed = parseDisposition(disposition) {
            return sanitizedName(parsed, fallback: "download")
        }
        let last = url.lastPathComponent
        return sanitizedName(last, fallback: "download")
    }

    static func parseDisposition(_ value: String) -> String? {
        if let range = value.range(of: "filename*=", options: .caseInsensitive) {
            let rest = value[range.upperBound...]
            var token = rest.split(separator: ";", maxSplits: 1).first.map(String.init) ?? String(rest)
            token = token.trimmingCharacters(in: .whitespacesAndNewlines)
            token = token.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if let separator = token.range(of: "''") {
                let encoded = String(token[separator.upperBound...])
                if let decoded = encoded.removingPercentEncoding, !decoded.isEmpty {
                    return decoded
                }
            }
            if let decoded = token.removingPercentEncoding, !decoded.isEmpty {
                return decoded
            }
        }
        if let range = value.range(of: "filename=", options: .caseInsensitive) {
            var token = String(value[range.upperBound...])
            token = token.split(separator: ";", maxSplits: 1).first.map(String.init) ?? token
            token = token.trimmingCharacters(in: .whitespacesAndNewlines)
            token = token.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !token.isEmpty {
                return token
            }
        }
        return nil
    }

    // MARK: - Range headers

    /// "bytes 0-0/12345" → 12345; "bytes */12345" → 12345.
    static func contentRangeTotal(_ value: String) -> Int64? {
        guard let slash = value.lastIndex(of: "/") else { return nil }
        let tail = value[value.index(after: slash)...]
            .trimmingCharacters(in: .whitespaces)
        return Int64(tail)
    }

    /// "bytes 0-1999999/12345" → 0.
    static func contentRangeStart(_ value: String) -> Int64? {
        guard value.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = value.dropFirst("bytes ".count)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int64(rest[rest.startIndex..<dash])
    }
}
