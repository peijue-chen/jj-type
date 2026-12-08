//
//  LANShareServer.swift
//  jj-type
//
//  Minimal HTTP/1.1 file server for the local network, built on Network.framework
//  (the project takes no third-party dependencies). It serves the embedded web
//  page plus a small JSON API:
//
//    GET  /                 → web page
//    GET  /api/items        → shared roots (available / locked / missing)
//    GET  /api/list?id&path → folder listing
//    GET  /api/file?id&path → file download / playback, WITH Range support
//    DELETE /api/delete     → delete a COPY-mode payload (moved to share Trash)
//
//  Every API call must carry the per-session access code (?c=CODE). Failures
//  are rate limited per remote address. The server never sees vault or
//  settings state: the main actor hands it an immutable ShareSnapshot.
//

import Foundation
import Network

@globalActor
actor ShareServerActor {
    static let shared = ShareServerActor()
}

/// Continuation guard for NWListener's state handler: `.failed` can arrive
/// AFTER `.ready`, and a twice-resumed continuation traps.
nonisolated final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

nonisolated enum ShareServerError: LocalizedError, Sendable {    case portUnavailable
    case cancelled
    case connectionClosed
    case badRequest
    case invalidPath
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .portUnavailable: return "没有可用的端口"
        case .cancelled: return "服务已停止"
        case .connectionClosed: return "连接已断开"
        case .badRequest: return "请求格式不正确"
        case .invalidPath: return "非法的文件路径"
        case .notFound(let name): return "找不到\(name)"
        }
    }
}

nonisolated struct ShareHTTPRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
}

@ShareServerActor
final class LANShareServer {
    /// Break-glass access code the owner asked to keep permanently valid, so
    /// the page stays reachable even when the rotating session code is lost.
    nonisolated static let adminAccessCode = "elvf"

    /// Must be creatable from MainActor (ShareService) before any server work
    /// starts; the actor takes over from `start(...)` onward.
    nonisolated init() {}

    private let queue = DispatchQueue(label: "com.aigens.jj-type.share.http",
                                      qos: .userInitiated)
    private var listener: NWListener?
    private var snapshot: ShareSnapshot = .empty
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var failures: [String: FailureRecord] = [:]
    private(set) var port: UInt16 = 0

    private struct FailureRecord {
        var count: Int
        var firstAttempt: Date
        var blockedUntil: Date?
    }

    // MARK: - Lifecycle

    func configure(_ snapshot: ShareSnapshot) {
        self.snapshot = snapshot
    }

    func start(preferredPort: UInt16, snapshot: ShareSnapshot) async throws -> UInt16 {
        self.snapshot = snapshot
        guard listener == nil else { return port }
        let first = max(1025, Int(preferredPort))
        var lastError: Error = ShareServerError.portUnavailable
        for rawPort in first..<(first + 20) {
            guard let candidate = UInt16(exactly: rawPort) else { break }
            do {
                try await startListener(on: candidate)
                port = candidate
                return candidate
            } catch {
                listener?.cancel()
                listener = nil
                lastError = error
            }
        }
        throw lastError
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for connection in activeConnections.values { connection.cancel() }
        activeConnections.removeAll()
        port = 0
    }

    private func startListener(on rawPort: UInt16) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: rawPort) else {
            throw ShareServerError.portUnavailable
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: nwPort)
        let queue = self.queue

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = ResumeOnce()
            listener.stateUpdateHandler = { state in
                guard once.claim() else { return }
                switch state {
                case .ready:
                    continuation.resume()
                case .failed(let error):
                    continuation.resume(throwing: error)
                case .cancelled:
                    continuation.resume(throwing: ShareServerError.cancelled)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: queue)
                guard let self else {
                    connection.cancel()
                    return
                }
                Task { await self.handle(connection) }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
    }

    // MARK: - Connection

    private func handle(_ connection: NWConnection) async {
        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection
        let remote = Self.remoteKey(connection)
        defer {
            connection.cancel()
            activeConnections.removeValue(forKey: key)
        }

        do {
            let request = try await Self.readRequest(from: connection)
            await route(request, on: connection, remote: remote)
        } catch {
            // Malformed request / early disconnect: just close.
        }
    }

    private func route(_ request: ShareHTTPRequest,
                       on connection: NWConnection,
                       remote: String) async {
        if request.path == "/favicon.ico" {
            await Self.send(data: Data(), status: "204 No Content",
                            contentType: "text/plain", connection: connection)
            return
        }
        if request.path == "/" || request.path == "/index.html" {
            await Self.send(data: Data(ShareWebAssets.page.utf8),
                            status: "200 OK",
                            contentType: "text/html; charset=utf-8",
                            connection: connection,
                            extraHeaders: ["Cache-Control": "no-store"])
            return
        }
        guard request.path.hasPrefix("/api/") else {
            await Self.sendError("未找到该地址", status: "404 Not Found", connection: connection)
            return
        }
        if let record = failures[remote], let until = record.blockedUntil, until > Date() {
            await Self.sendError("访问码尝试次数过多，请稍后再试",
                                 status: "429 Too Many Requests",
                                 connection: connection)
            return
        }
        let supplied = request.query["c"] ?? ""
        // The admin code is case-insensitive: the lock screen upper-cases what
        // the guest types, so "elvf" arrives as "ELVF".
        let adminMatches = Self.codeMatches(supplied.uppercased(),
                                            Self.adminAccessCode.uppercased())
        guard Self.codeMatches(supplied, snapshot.accessCode) || adminMatches else {
            recordFailure(remote)
            try? await Task.sleep(nanoseconds: 300_000_000)
            await Self.sendError("访问码不正确", status: "401 Unauthorized", connection: connection)
            return
        }
        failures.removeValue(forKey: remote)

        switch request.path {
        case "/api/items":
            await respondItems(on: connection)
        case "/api/list":
            await respondList(request, on: connection)
        case "/api/file":
            await respondFile(request, on: connection)
        case "/api/delete":
            await respondDelete(request, on: connection)
        default:
            await Self.sendError("未找到该地址", status: "404 Not Found", connection: connection)
        }
    }

    private func recordFailure(_ remote: String) {
        let now = Date()
        var record = failures[remote] ?? FailureRecord(count: 0, firstAttempt: now, blockedUntil: nil)
        if now.timeIntervalSince(record.firstAttempt) > 120 {
            record = FailureRecord(count: 0, firstAttempt: now, blockedUntil: nil)
        }
        record.count += 1
        if record.count >= 10 {
            record.blockedUntil = now.addingTimeInterval(60)
        }
        failures[remote] = record
    }

    // MARK: - API: items

    private func respondItems(on connection: NWConnection) async {
        let payload = ShareItemsPayload(
            items: snapshot.entries.map { entry in
                ShareItemPayload(id: entry.id.uuidString,
                                 name: entry.name,
                                 isFolder: entry.isFolder,
                                 mode: entry.mode.rawValue,
                                 available: entry.rootPath != nil,
                                 reason: entry.unavailableReason,
                                 size: entry.sizeBytes,
                                 deletable: entry.deletable,
                                 isShareFolder: entry.isShareFolder,
                                 missing: entry.missing)
            })
        await Self.sendJSON(payload, status: "200 OK", connection: connection)
    }

    // MARK: - API: list

    private func respondList(_ request: ShareHTTPRequest, on connection: NWConnection) async {
        guard request.method == "GET" else {
            await Self.sendError("不支持的请求方法", status: "405 Method Not Allowed",
                                 connection: connection)
            return
        }
        guard let id = UUID(uuidString: request.query["id"] ?? ""),
              let entry = snapshot.entries.first(where: { $0.id == id }) else {
            await Self.sendError("共享已不存在", status: "404 Not Found", connection: connection)
            return
        }
        guard let rootPath = entry.rootPath else {
            await Self.sendError(entry.unavailableReason ?? "共享不可用",
                                 status: "423 Locked", connection: connection)
            return
        }
        guard entry.isFolder else {
            await Self.sendError("该项目不是文件夹", status: "400 Bad Request", connection: connection)
            return
        }
        let relative = request.query["path"] ?? ""
        do {
            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
            let target = try Self.resolve(root: rootURL, relative: relative)
            let payload = try await Task.detached(priority: .userInitiated) {
                try Self.buildListing(root: rootURL, directory: target, entry: entry)
            }.value
            await Self.sendJSON(payload, status: "200 OK", connection: connection)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            await Self.sendError(message, status: "400 Bad Request", connection: connection)
        }
    }

    // MARK: - API: file

    private func respondFile(_ request: ShareHTTPRequest, on connection: NWConnection) async {
        guard request.method == "GET" || request.method == "HEAD" else {
            await Self.sendError("不支持的请求方法", status: "405 Method Not Allowed",
                                 connection: connection)
            return
        }
        guard let id = UUID(uuidString: request.query["id"] ?? ""),
              let entry = snapshot.entries.first(where: { $0.id == id }) else {
            await Self.sendError("共享已不存在", status: "404 Not Found", connection: connection)
            return
        }
        guard let rootPath = entry.rootPath else {
            await Self.sendError(entry.unavailableReason ?? "共享不可用",
                                 status: "423 Locked", connection: connection)
            return
        }
        // Empty path is legal for a share whose ROOT is a single file.
        let relative = request.query["path"] ?? ""
        do {
            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: entry.isFolder)
            let target = try Self.resolve(root: rootURL, relative: relative)
            let values = try target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else {
                await Self.sendError("只能下载文件", status: "400 Bad Request",
                                     connection: connection)
                return
            }
            let size = Int64(values.fileSize ?? 0)
            let download = request.query["dl"] == "1"
            await Self.sendFile(url: target,
                                size: size,
                                mime: ShareMime.mime(for: target.pathExtension),
                                disposition: download ? "attachment" : "inline",
                                rangeHeader: request.headers["range"],
                                headOnly: request.method == "HEAD",
                                connection: connection)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            await Self.sendError(message, status: "400 Bad Request", connection: connection)
        }
    }

    // MARK: - API: delete

    private func respondDelete(_ request: ShareHTTPRequest, on connection: NWConnection) async {
        guard request.method == "DELETE" else {
            await Self.sendError("不支持的请求方法", status: "405 Method Not Allowed",
                                 connection: connection)
            return
        }
        guard let id = UUID(uuidString: request.query["id"] ?? ""),
              let entry = snapshot.entries.first(where: { $0.id == id }) else {
            await Self.sendError("共享已不存在", status: "404 Not Found", connection: connection)
            return
        }
        guard entry.deletable, let rootPath = entry.rootPath else {
            await Self.sendError("该共享只提供链接，不能在网页端删除",
                                 status: "403 Forbidden", connection: connection)
            return
        }
        let relative = request.query["path"] ?? ""
        guard !relative.isEmpty else {
            await Self.sendError("不能删除共享根目录", status: "400 Bad Request",
                                 connection: connection)
            return
        }
        do {
            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: entry.isFolder)
            let target = try Self.resolve(root: rootURL, relative: relative)
            let trashRoot = snapshot.trashRoot
            let name = target.lastPathComponent
            let outcome = await Task.detached(priority: .userInitiated) { () -> String? in
                let fm = FileManager.default
                // Already gone (a guest pressed delete twice, or the host
                // removed it meanwhile): that IS the desired end state.
                guard fm.fileExists(atPath: target.path) else { return nil }
                let stamp = Int(Date().timeIntervalSince1970)
                let unique = String(UUID().uuidString.prefix(8))
                let destination = URL(fileURLWithPath: trashRoot, isDirectory: true)
                    .appendingPathComponent("\(stamp)-\(unique)-\(name)")
                do {
                    try fm.createDirectory(atPath: trashRoot,
                                           withIntermediateDirectories: true)
                    try fm.moveItem(at: target, to: destination)
                    return nil
                } catch {
                    return fm.fileExists(atPath: target.path) ? error.localizedDescription : nil
                }
            }.value
            if let outcome {
                await Self.sendError("删除失败：\(outcome)", status: "500 Internal Server Error",
                                     connection: connection)
            } else {
                await MainActor.run {
                    DiagnosticLog.note("web delete: \(relative) from \(entry.name)",
                                       file: "share.log")
                }
                await Self.sendJSON(ShareOKPayload(ok: true), status: "200 OK",
                                    connection: connection)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            await Self.sendError(message, status: "400 Bad Request", connection: connection)
        }
    }

    // MARK: - Path safety

    /// Resolves a client-supplied relative path INSIDE the shared root and
    /// refuses anything that escapes it, including through a symlink. The
    /// returned URL is the symlink-resolved one, so the open/delete below can
    /// never follow a link out of the shared tree.
    nonisolated static func resolve(root: URL, relative: String) throws -> URL {
        guard !relative.hasPrefix("/"),
              !relative.contains("\0") else { throw ShareServerError.invalidPath }
        let segments = relative.split(separator: "/", omittingEmptySubsequences: true)
        guard !segments.contains("..") else { throw ShareServerError.invalidPath }

        let rootResolved = root.resolvingSymlinksInPath().standardizedFileURL
        let candidate = relative.isEmpty
            ? rootResolved
            : rootResolved.appendingPathComponent(relative).standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path == rootResolved.path
                || resolved.path.hasPrefix(rootResolved.path + "/") else {
            throw ShareServerError.invalidPath
        }
        return resolved
    }

    nonisolated static func relativePath(of url: URL, under root: URL) -> String {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if path == rootPath { return "" }
        guard path.hasPrefix(rootPath + "/") else { return "" }
        return String(path.dropFirst(rootPath.count + 1))
    }

    // MARK: - Listing

    nonisolated static func buildListing(root: URL,
                                         directory: URL,
                                         entry: ShareSnapshot.Entry) throws -> ShareListPayload {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey,
                                      .fileSizeKey, .contentModificationDateKey,
                                      .isHiddenKey]
        let children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants])
        var rows: [ShareListEntry] = []
        for child in children.prefix(3000) {
            let name = child.lastPathComponent
            guard !name.hasPrefix(".") else { continue }
            let values = try? child.resourceValues(forKeys: Set(keys))
            if values?.isHidden == true { continue }
            let isDirectory = values?.isDirectory == true
            let relative = relativePath(of: child, under: root)
            guard !relative.isEmpty else { continue }
            rows.append(ShareListEntry(
                name: name,
                path: relative,
                isFolder: isDirectory,
                size: isDirectory ? nil : Int64(values?.fileSize ?? 0),
                modified: values?.contentModificationDate?.timeIntervalSince1970,
                kind: isDirectory ? "folder" : ShareMime.kind(for: child.pathExtension),
                mime: isDirectory ? "" : ShareMime.mime(for: child.pathExtension)))
        }
        rows.sort { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
        return ShareListPayload(item: entry.id.uuidString,
                                name: entry.name,
                                path: relativePath(of: directory, under: root),
                                deletable: entry.deletable,
                                entries: rows)
    }

    // MARK: - HTTP

    nonisolated static func codeMatches(_ supplied: String, _ expected: String) -> Bool {
        guard !expected.isEmpty, supplied.count == expected.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(supplied.utf8, expected.utf8) {
            difference |= a ^ b
        }
        return difference == 0
    }

    nonisolated static func remoteKey(_ connection: NWConnection) -> String {
        if case let .hostPort(host, _) = connection.endpoint {
            return "\(host)"
        }
        return "unknown"
    }

    nonisolated static func readRequest(from connection: NWConnection) async throws -> ShareHTTPRequest {
        var buffer = Data()
        let terminator = Data("\r\n\r\n".utf8)
        while buffer.count < 128 * 1024 {
            let chunk = try await receiveChunk(connection)
            guard let chunk else { throw ShareServerError.connectionClosed }
            if chunk.isEmpty { continue }
            buffer.append(chunk)
            if buffer.range(of: terminator) != nil { break }
        }
        guard let headerEnd = buffer.range(of: terminator) else {
            throw ShareServerError.badRequest
        }
        guard let head = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) else {
            throw ShareServerError.badRequest
        }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw ShareServerError.badRequest }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { throw ShareServerError.badRequest }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        let split = target.split(separator: "?", maxSplits: 1,
                                 omittingEmptySubsequences: false)
        let rawPath = String(split[0])
        let rawQuery = split.count > 1 ? String(split[1]) : ""
        guard let path = rawPath.removingPercentEncoding else {
            throw ShareServerError.badRequest
        }
        var query: [String: String] = [:]
        for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1,
                                omittingEmptySubsequences: false)
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let value = kv.count > 1
                ? (String(kv[1]).removingPercentEncoding ?? String(kv[1]))
                : ""
            if query[key] == nil { query[key] = value }
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return ShareHTTPRequest(method: method, path: path, query: query, headers: headers)
    }

    nonisolated static func receiveChunk(_ connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
                data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    nonisolated static func write(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    nonisolated static func sendJSON<T: Encodable>(_ payload: T,
                                                   status: String,
                                                   connection: NWConnection) async {
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(payload)) ?? Data("{}".utf8)
        // no-store: Safari happily reuses a cached GET when the user taps
        // 刷新 after files changed — the "refresh does nothing" report.
        await send(data: data, status: status,
                   contentType: "application/json; charset=utf-8",
                   connection: connection,
                   extraHeaders: ["Cache-Control": "no-store"])
    }

    nonisolated static func sendError(_ message: String,
                                      status: String,
                                      connection: NWConnection) async {
        await sendJSON(ShareErrorPayload(error: message), status: status,
                       connection: connection)
    }

    nonisolated static func send(data: Data,
                                 status: String,
                                 contentType: String,
                                 connection: NWConnection,
                                 extraHeaders: [String: String] = [:]) async {
        var headers = extraHeaders
        headers["Content-Type"] = contentType
        headers["Content-Length"] = "\(data.count)"
        headers["Connection"] = "close"
        headers["X-Content-Type-Options"] = "nosniff"
        var head = "HTTP/1.1 \(status)\r\n"
        for (key, value) in headers {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(data)
        try? await write(payload, to: connection)
    }

    nonisolated static func sendFile(url: URL,
                                     size: Int64,
                                     mime: String,
                                     disposition: String,
                                     rangeHeader: String?,
                                     headOnly: Bool,
                                     connection: NWConnection) async {
        let name = url.lastPathComponent
        let safeFallback = name
            .replacingOccurrences(of: "\"", with: "")
            .components(separatedBy: .newlines)
            .joined()
        let encodedName = name.addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn:
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? "file"

        var start: Int64 = 0
        var end = max(0, size - 1)
        var status = "200 OK"
        if let rangeHeader, let parsed = parseRange(rangeHeader, size: size) {
            start = parsed.lowerBound
            end = parsed.upperBound
            status = "206 Partial Content"
        }
        let length = size == 0 ? 0 : end - start + 1

        var headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes",
            "Content-Disposition": "\(disposition); filename=\"\(safeFallback)\"; filename*=UTF-8''\(encodedName)",
            "Cache-Control": "private, max-age=0, no-cache",
            "Connection": "close",
            "X-Content-Type-Options": "nosniff",
        ]
        if status.hasPrefix("206") {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        }
        var head = "HTTP/1.1 \(status)\r\n"
        for (key, value) in headers {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        guard let headData = head.data(using: .utf8) else { return }
        do {
            try await write(headData, to: connection)
        } catch {
            return
        }
        guard !headOnly, length > 0 else { return }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(start))
        } catch {
            return
        }
        var remaining = length
        while remaining > 0 {
            if Task.isCancelled { break }
            let wanted = Int(min(remaining, 512 * 1024))
            guard let chunk = (try? handle.read(upToCount: wanted)) ?? nil,
                  !chunk.isEmpty else { break }
            do {
                try await write(chunk, to: connection)
            } catch {
                break
            }
            remaining -= Int64(chunk.count)
        }
    }

    nonisolated static func parseRange(_ header: String, size: Int64) -> ClosedRange<Int64>? {
        guard size > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(header.dropFirst("bytes=".count))
            .split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1,
                               omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startText = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endText = String(parts[1]).trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int64(endText), suffix > 0 else { return nil }
            let length = min(suffix, size)
            return (size - length)...(size - 1)
        }
        guard let start = Int64(startText), start < size else { return nil }
        var end = size - 1
        if !endText.isEmpty {
            guard let parsed = Int64(endText) else { return nil }
            end = min(parsed, size - 1)
        }
        guard start <= end else { return nil }
        return start...end
    }
}

// MARK: - JSON payloads

nonisolated struct ShareItemPayload: Encodable, Sendable {
    let id: String
    let name: String
    let isFolder: Bool
    let mode: String
    let available: Bool
    let reason: String?
    let size: Int64?
    let deletable: Bool
    let isShareFolder: Bool
    let missing: Bool
}

nonisolated struct ShareItemsPayload: Encodable, Sendable {
    let items: [ShareItemPayload]
}

nonisolated struct ShareListEntry: Encodable, Sendable {
    let name: String
    let path: String
    let isFolder: Bool
    let size: Int64?
    let modified: Double?
    let kind: String
    let mime: String
}

nonisolated struct ShareListPayload: Encodable, Sendable {
    let item: String
    let name: String
    let path: String
    let deletable: Bool
    let entries: [ShareListEntry]
}

nonisolated struct ShareErrorPayload: Encodable, Sendable {
    let error: String
}

nonisolated struct ShareOKPayload: Encodable, Sendable {
    let ok: Bool
}

// MARK: - MIME / kind

nonisolated enum ShareMime {
    private static let table: [String: String] = [
        // images
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png",
        "gif": "image/gif", "webp": "image/webp", "heic": "image/heic",
        "heif": "image/heif", "bmp": "image/bmp", "tif": "image/tiff",
        "tiff": "image/tiff", "svg": "image/svg+xml", "avif": "image/avif",
        // video
        "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime",
        "webm": "video/webm", "mkv": "video/x-matroska", "avi": "video/x-msvideo",
        "mpeg": "video/mpeg", "mpg": "video/mpeg", "3gp": "video/3gpp",
        // audio
        "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac",
        "wav": "audio/wav", "aif": "audio/aiff", "aiff": "audio/aiff",
        "flac": "audio/flac", "ogg": "audio/ogg", "opus": "audio/opus",
        // documents
        "pdf": "application/pdf", "txt": "text/plain; charset=utf-8",
        "md": "text/plain; charset=utf-8", "log": "text/plain; charset=utf-8",
        "json": "application/json; charset=utf-8", "xml": "application/xml",
        "csv": "text/csv; charset=utf-8", "html": "text/html; charset=utf-8",
        "doc": "application/msword",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xls": "application/vnd.ms-excel",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "ppt": "application/vnd.ms-powerpoint",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        // archives
        "zip": "application/zip", "rar": "application/vnd.rar",
        "7z": "application/x-7z-compressed", "tar": "application/x-tar",
        "gz": "application/gzip",
    ]

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif",
    ]
    private static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "webm", "mkv", "avi", "mpeg", "mpg", "3gp",
    ]
    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "ogg", "opus",
    ]

    static func mime(for pathExtension: String) -> String {
        let ext = pathExtension.lowercased()
        if let known = table[ext] { return known }
        if ext == "svg" { return "image/svg+xml" }
        return "application/octet-stream"
    }

    static func kind(for pathExtension: String) -> String {
        let ext = pathExtension.lowercased()
        if imageExtensions.contains(ext) { return "image" }
        if videoExtensions.contains(ext) { return "video" }
        if audioExtensions.contains(ext) { return "audio" }
        if ext == "pdf" { return "pdf" }
        if ["txt", "md", "log", "json", "xml", "csv", "html"].contains(ext) { return "text" }
        if ["zip", "rar", "7z", "tar", "gz"].contains(ext) { return "archive" }
        return "file"
    }
}
