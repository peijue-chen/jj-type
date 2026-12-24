//
//  DownloadProbe.swift
//  jj-type
//
//  Link probe: asks the server for metadata (size, validators, name) and
//  confirms range support with a real `bytes=0-0` request. The probe session
//  is invalidated before returning, so an ignored Range header can never
//  stream the whole file into memory.
//

import Foundation

nonisolated enum DownloadProbe {

    static func probe(_ urlString: String) async throws -> DownloadProbeResult {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw DownloadError.invalidURL
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        // HEAD gives metadata without a body; some servers reject it, in which
        // case the Range GET below supplies the same headers.
        var headETag: String?
        var headLastModified: String?
        var headDisposition: String?
        var headLength: Int64 = 0

        var headRequest = URLRequest(url: url)
        headRequest.httpMethod = "HEAD"
        if let (_, response) = try? await session.data(for: headRequest),
           let http = response as? HTTPURLResponse,
           (200..<400).contains(http.statusCode) {
            headETag = http.value(forHTTPHeaderField: "ETag")
            headLastModified = http.value(forHTTPHeaderField: "Last-Modified")
            headDisposition = http.value(forHTTPHeaderField: "Content-Disposition")
            headLength = http.expectedContentLength > 0 ? http.expectedContentLength : 0
        }

        var rangeRequest = URLRequest(url: url)
        rangeRequest.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        // Never iterate `bytes`: headers are all we need, and the deferred
        // session invalidation cancels the connection before a body can flow.
        let (bytes, response) = try await session.bytes(for: rangeRequest)
        _ = bytes

        guard let http = response as? HTTPURLResponse else {
            throw DownloadError.invalidResponse
        }
        let effectiveURL = http.url ?? url
        let etag = http.value(forHTTPHeaderField: "ETag") ?? headETag
        let lastModified = http.value(forHTTPHeaderField: "Last-Modified") ?? headLastModified
        let disposition = http.value(forHTTPHeaderField: "Content-Disposition") ?? headDisposition
        let fileName = DownloadFiles.fileName(disposition: disposition, url: effectiveURL)

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let expectsHTML = Self.isHTMLDocumentURL(url) || Self.isHTMLDocumentURL(effectiveURL)

        if http.statusCode == 206 {
            let total = DownloadFiles.contentRangeTotal(
                http.value(forHTTPHeaderField: "Content-Range") ?? "")
            guard let total, total > 0 else {
                throw DownloadError.missingLength
            }
            return DownloadProbeResult(url: effectiveURL,
                                       totalBytes: total,
                                       supportsRanges: true,
                                       etag: etag,
                                       lastModified: lastModified,
                                       fileName: fileName)
        }

        if http.statusCode == 200 {
            // A login/unauthorized landing page is served as an ordinary page
            // (often chunked, hence no length); report the real cause instead
            // of "missing size" and never save that HTML as the file.
            if contentType.contains("text/html") {
                if effectiveURL != url, Self.isLoginLanding(effectiveURL) {
                    throw DownloadError.loginRequired
                }
                if !expectsHTML {
                    throw DownloadError.notAFile
                }
            }
            let length = http.expectedContentLength > 0
                ? http.expectedContentLength
                : (http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? headLength)
            guard length > 0 else {
                throw DownloadError.missingLength
            }
            return DownloadProbeResult(url: effectiveURL,
                                       totalBytes: length,
                                       supportsRanges: false,
                                       etag: etag,
                                       lastModified: lastModified,
                                       fileName: fileName)
        }

        if http.statusCode == 401 {
            throw DownloadError.loginRequired
        }
        throw DownloadError.httpStatus(http.statusCode)
    }

    private static func isHTMLDocumentURL(_ url: URL) -> Bool {
        ["html", "htm", "xhtml"].contains(url.pathExtension.lowercased())
    }

    private static func isLoginLanding(_ url: URL) -> Bool {
        let segments = url.path.lowercased().split(separator: "/").map(String.init)
        if segments.contains("unauthorized") { return true }
        guard let last = segments.last else { return false }
        return ["login", "signin", "sign-in", "sign_in", "signon"].contains(last)
    }
}
