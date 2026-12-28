//
//  APIExecutor.swift
//  jj-type
//
//  URLSession execution for the API client: one ephemeral, cache-free session,
//  user headers applied as-is, and a raw body with an inferred Content-Type
//  when the user did not set one. Errors are mapped to Chinese messages.
//

import Foundation
import UniformTypeIdentifiers

nonisolated enum APIExecutorError: LocalizedError {
    case invalidURL
    case invalidBody(String)
    case bodyNotAllowed(String)
    case notHTTP
    case transport(String)
    case cancelled
    case responseTooLarge(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "URL 无效，请检查地址"
        case .invalidBody(let message): return message
        case .bodyNotAllowed(let method):
            return "\(method) 请求无法携带请求体（系统限制），请改用 POST 或清空请求体"
        case .notHTTP: return "响应不是 HTTP 响应"
        case .transport(let message): return message
        case .cancelled: return "请求已取消"
        case .responseTooLarge(let received):
            let limit = APIExecutor.maxResponseBytes / 1024 / 1024
            return "响应过大，已中止下载（上限 \(limit) MB，已接收 \(max(1, received / 1024 / 1024)) MB）；"
                + "大文件请改用浏览器或命令行下载"
        }
    }
}

nonisolated enum APIExecutor {
    /// Hard ceiling on a buffered response: beyond this the task is aborted and
    /// the user is told to stream the download elsewhere.
    static let maxResponseBytes = 32 * 1024 * 1024

    private static let configuration: URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 120
        return configuration
    }()

    static func execute(_ spec: APIRequestSpec) async throws -> APIResponse {
        guard let url = spec.resolvedURL() else { throw APIExecutorError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = spec.method.rawValue
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData

        var hasContentType = false
        for header in spec.activeHeaders {
            request.addValue(header.value, forHTTPHeaderField: header.key)
            if header.key.lowercased() == "content-type" { hasContentType = true }
        }

        // `resolveBody` reads the selected binary file from disk, and this whole
        // function inherits the caller's actor — the window controller calls it
        // from the main actor, so a huge or blocked file (a FIFO, `/dev/zero`)
        // would hang the UI before the first `await` ever happened.
        let resolved = try await Task.detached(priority: .userInitiated) {
            try resolveBody(spec)
        }.value
        if let body = resolved {
            // CFNetwork refuses a body on GET outright (URLError -1103, whose
            // system text is the meaningless "resource exceeds maximum size"),
            // so name the constraint and the fix before the request goes out.
            if spec.method == .get || spec.method == .head {
                throw APIExecutorError.bodyNotAllowed(spec.method.rawValue)
            }
            request.httpBody = body.data
            if let contentType = body.contentType {
                // For the structured modes the type MUST describe the bytes we
                // just generated: a stale `multipart/form-data; boundary=…`
                // imported from a copied cURL command makes the server see an
                // empty form. A user type still wins for `raw`.
                let mustMatchBody = spec.bodyMode == .formData || spec.bodyMode == .urlEncoded
                if !hasContentType || mustMatchBody {
                    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
                }
            }
        }

        let started = Date()
        do {
            // Session-delegate transfer rather than `data(for:)`: that async API
            // buffers without a ceiling, so an endless `text/event-stream` or a
            // multi-GB download would be pulled into memory whole. (It also does
            // NOT forward `didReceive data:` to a delegate passed to
            // `data(for:delegate:)` — verified live, the body came back empty.)
            let (data, response) = try await BoundedCollector(limit: Self.maxResponseBytes)
                .run(request, configuration: Self.configuration)
            guard let http = response as? HTTPURLResponse else { throw APIExecutorError.notHTTP }
            let duration = Date().timeIntervalSince(started)
            var headers: [APIResponseHeader] = []
            for (name, value) in http.allHeaderFields {
                let key = (name as? String) ?? "\(name)"
                let val = (value as? String) ?? "\(value)"
                headers.append(APIResponseHeader(name: key, value: val))
            }
            headers.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return APIResponse(statusCode: http.statusCode,
                               statusText: HTTPStatusText.text(for: http.statusCode),
                               headers: headers,
                               body: data,
                               duration: duration,
                               finalURL: http.url,
                               mimeType: http.mimeType)
        } catch let error as URLError {
            if error.code == .cancelled { throw APIExecutorError.cancelled }
            throw APIExecutorError.transport(message(for: error))
        }
    }

    struct ResolvedBody {
        let data: Data
        let contentType: String?
    }

    /// Builds the outgoing payload for the selected mode. Returns nil when the
    /// mode has nothing to send (none, or an empty raw / pair list).
    static func resolveBody(_ spec: APIRequestSpec) throws -> ResolvedBody? {
        switch spec.bodyMode {
        case .none:
            return nil
        case .raw:
            guard !spec.rawBody.isEmpty else { return nil }
            return ResolvedBody(data: Data(spec.rawBody.utf8),
                                contentType: spec.rawFormat.contentType)
        case .urlEncoded:
            let pairs = spec.urlEncoded
                .filter { $0.enabled && !$0.key.isEmpty }
                .map { (key: $0.key, value: $0.value) }
            guard !pairs.isEmpty else { return nil }
            let encoded = FormEncoding.encodeQueryPairs(pairs: pairs)
            return ResolvedBody(data: Data(encoded.utf8),
                                contentType: "application/x-www-form-urlencoded")
        case .formData:
            let fields = spec.formData
                .filter { $0.enabled && !$0.key.isEmpty }
                .map { (name: $0.key, value: $0.value) }
            guard let multipart = MultipartForm.build(fields: fields) else { return nil }
            return ResolvedBody(data: Data(multipart.body.utf8),
                                contentType: multipart.contentType)
        case .binary:
            let path = spec.binaryFilePath?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !path.isEmpty else {
                throw APIExecutorError.invalidBody("请选择要发送的二进制文件")
            }
            let url = URL(fileURLWithPath: path)
            // The path can come from pasted cURL text, so a FIFO or `/dev/zero`
            // must not be able to hang the read or balloon it past RAM.
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else {
                throw APIExecutorError.invalidBody("只能发送普通文件：\(url.lastPathComponent)")
            }
            if let size = values?.fileSize, size > Self.maxResponseBytes {
                throw APIExecutorError.invalidBody(
                    "文件过大（\(size / 1024 / 1024) MB，上限 \(Self.maxResponseBytes / 1024 / 1024) MB）")
            }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw APIExecutorError.invalidBody("无法读取文件：\(url.lastPathComponent)")
            }
            let ext = url.pathExtension
            let mime = ext.isEmpty
                ? nil
                : UTType(filenameExtension: ext)?.preferredMIMEType
            return ResolvedBody(data: data, contentType: mime ?? "application/octet-stream")
        }
    }

    private static func message(for error: URLError) -> String {
        switch error.code {
        case .cannotFindHost:
            return "无法解析域名：\(error.failingURL?.host ?? "未知主机")"
        case .cannotConnectToHost:
            return "无法连接到主机：\(error.failingURL?.host ?? "未知主机")"
        case .timedOut:
            return "请求超时（60 秒）"
        case .notConnectedToInternet:
            return "网络未连接"
        case .networkConnectionLost:
            return "网络连接已断开"
        case .dnsLookupFailed:
            return "DNS 解析失败"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return "TLS 证书校验失败：\(error.localizedDescription)"
        case .unsupportedURL:
            return "不支持的 URL"
        case .dataLengthExceedsMaximum:
            return "请求体过大，系统拒绝发送"
        case .cannotParseResponse:
            return "响应格式无法解析（服务端可能返回了非 HTTP 内容）"
        case .httpTooManyRedirects:
            return "重定向次数过多，请检查地址是否互相跳转"
        case .cannotOpenFile:
            return "无法打开请求体文件，请确认文件仍然存在且可读"
        case .badURL:
            return "URL 格式不正确"
        default:
            return error.localizedDescription
        }
    }
}

/// Collects response bytes and aborts the task once a ceiling is passed, so an
/// unbounded stream can never grow the app's memory. URLSession calls the
/// delegate on its own serial queue; the lock covers the caller-side reads.
nonisolated final class BoundedCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var bytes = 0
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var task: URLSessionDataTask?

    init(limit: Int) {
        self.limit = limit
        super.init()
    }

    func run(_ request: URLRequest,
             configuration: URLSessionConfiguration) async throws -> (Data, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                // The collector IS the session delegate, which is what makes
                // `didReceive data:` fire at all; the session is invalidated as
                // soon as the task settles so no connection outlives the request.
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                lock.lock()
                let dataTask = session.dataTask(with: request)
                task = dataTask
                lock.unlock()
                dataTask.resume()
            }
        } onCancel: {
            // Cancelling the wrapper Task has to abort the transfer too, or a
            // "cancelled" request keeps downloading until the server finishes.
            lock.lock()
            let running = task
            lock.unlock()
            running?.cancel()
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        lock.lock()
        bytes += data.count
        let abort = bytes > limit
        if !abort { buffer.append(data) }
        lock.unlock()
        if abort { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        let snapshot = buffer
        let received = bytes
        lock.unlock()
        // URLSession retains its delegate strongly until it is invalidated, so
        // this is also what releases the collector (and the connection) per request.
        session.finishTasksAndInvalidate()
        guard let pending else { return }
        if received > limit {
            // The cap aborts the task, so the resulting -999 must read as
            // "响应过大", not "请求已取消".
            pending.resume(throwing: APIExecutorError.responseTooLarge(received))
        } else if let response = task.response, error == nil {
            pending.resume(returning: (snapshot, response))
        } else if let error {
            pending.resume(throwing: error)
        } else {
            pending.resume(throwing: APIExecutorError.transport("请求未完成"))
        }
    }
}

