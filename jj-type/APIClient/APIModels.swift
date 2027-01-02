//
//  APIModels.swift
//  jj-type
//
//  Value types for the lightweight Postman-style API client: request spec
//  (method / URL / headers / raw body), saved request, collection and the
//  response snapshot. All nonisolated so parsing and network execution can
//  run off the main actor.
//

import Foundation

nonisolated enum HTTPMethod: String, Codable, CaseIterable, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case patch = "PATCH"
    case delete = "DELETE"
    case head = "HEAD"
    case options = "OPTIONS"

    /// Lenient on purpose: a strict raw-value decode throws for ONE unknown value,
    /// which fails its parent request, then its collection, and the whole
    /// persisted library decoded to nothing.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = HTTPMethod(rawValue: raw.uppercased()) ?? .get
    }
}

/// Postman-style request body modes.
nonisolated enum APIBodyMode: String, Codable, CaseIterable, Sendable {
    case none
    case formData = "form-data"
    case urlEncoded = "x-www-form-urlencoded"
    case raw
    case binary

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = APIBodyMode(rawValue: raw) ?? .none
    }

    var displayName: String {
        switch self {
        case .none: return "none"
        case .formData: return "form-data"
        case .urlEncoded: return "x-www-form-urlencoded"
        case .raw: return "raw"
        case .binary: return "binary"
        }
    }
}

/// Postman raw-body language selector; also decides the inferred Content-Type.
nonisolated enum APIRawFormat: String, Codable, CaseIterable, Sendable {
    case text
    case json
    case xml
    case html
    case javascript

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = APIRawFormat(rawValue: raw.lowercased()) ?? .text
    }

    var displayName: String {
        switch self {
        case .text: return "Text"
        case .json: return "JSON"
        case .xml: return "XML"
        case .html: return "HTML"
        case .javascript: return "JavaScript"
        }
    }

    var contentType: String {
        switch self {
        case .text: return "text/plain"
        case .json: return "application/json"
        case .xml: return "application/xml"
        case .html: return "text/html"
        case .javascript: return "application/javascript"
        }
    }

    static func detect(body: String, contentType: String?) -> APIRawFormat {
        if let lower = contentType?.lowercased() {
            if lower.contains("json") { return .json }
            if lower.contains("xml") { return .xml }
            if lower.contains("html") { return .html }
            if lower.contains("javascript") || lower.contains("ecmascript") { return .javascript }
            if lower.contains("text/plain") { return .text }
        }
        if APIBodyParsing.looksLikeJSON(body) { return .json }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") {
            let lower = trimmed.lowercased()
            if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") { return .html }
            return .xml
        }
        return .text
    }
}

/// The Apifox-style body strip: one pill row that merges the two model axes
/// (body mode + raw language) into a single choice, so `JSON` means
/// `.raw` + `.json` instead of two popups.
nonisolated enum APIBodyPill: String, CaseIterable, Sendable {
    case none
    case formData
    case urlEncoded
    case json
    case xml
    case text
    case html
    case javascript
    case binary

    var displayName: String {
        switch self {
        case .none: return "none"
        case .formData: return "form-data"
        case .urlEncoded: return "x-www-form-urlencoded"
        case .json: return "JSON"
        case .xml: return "XML"
        case .text: return "Text"
        case .html: return "HTML"
        case .javascript: return "JavaScript"
        case .binary: return "Binary"
        }
    }

    var bodyMode: APIBodyMode {
        switch self {
        case .none: return .none
        case .formData: return .formData
        case .urlEncoded: return .urlEncoded
        case .binary: return .binary
        case .json, .xml, .text, .html, .javascript: return .raw
        }
    }

    var rawFormat: APIRawFormat {
        switch self {
        case .json: return .json
        case .xml: return .xml
        case .html: return .html
        case .javascript: return .javascript
        case .none, .formData, .urlEncoded, .binary, .text: return .text
        }
    }

    static func from(mode: APIBodyMode, format: APIRawFormat) -> APIBodyPill {
        switch mode {
        case .none: return .none
        case .formData: return .formData
        case .urlEncoded: return .urlEncoded
        case .binary: return .binary
        case .raw:
            switch format {
            case .json: return .json
            case .xml: return .xml
            case .html: return .html
            case .javascript: return .javascript
            case .text: return .text
            }
        }
    }

    /// Sent Content-Type when the user has not set one by hand.
    var contentTypeHint: String {
        switch self {
        case .none: return "不发送请求体"
        case .formData: return "multipart/form-data"
        case .urlEncoded: return "application/x-www-form-urlencoded"
        case .binary: return "按文件类型自动识别"
        case .json, .xml, .text, .html, .javascript: return rawFormat.contentType
        }
    }
}

/// One enabled/disabled key-value row shared by headers, form-data and
/// x-www-form-urlencoded bodies.
nonisolated struct APIBodyField: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var enabled: Bool = true
    var key: String = ""
    var value: String = ""
}

nonisolated struct APIHeader: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var enabled: Bool = true
    var key: String = ""
    var value: String = ""
}

nonisolated struct APIRequestSpec: Codable, Equatable, Sendable {
    var method: HTTPMethod = .get
    var url: String = ""
    var headers: [APIHeader] = []
    var bodyMode: APIBodyMode = .none
    var rawBody: String = ""
    var rawFormat: APIRawFormat = .text
    var formData: [APIBodyField] = []
    var urlEncoded: [APIBodyField] = []
    var binaryFilePath: String? = nil
    /// Attached authentication profile (reference only — the secret stays in the
    /// Keychain, so this id is safe to persist).
    var authProfileID: UUID? = nil

    init(method: HTTPMethod = .get, url: String = "", headers: [APIHeader] = [],
         bodyMode: APIBodyMode = .none, rawBody: String = "", rawFormat: APIRawFormat = .text,
         formData: [APIBodyField] = [], urlEncoded: [APIBodyField] = [],
         binaryFilePath: String? = nil, authProfileID: UUID? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.bodyMode = bodyMode
        self.rawBody = rawBody
        self.rawFormat = rawFormat
        self.formData = formData
        self.urlEncoded = urlEncoded
        self.binaryFilePath = binaryFilePath
        self.authProfileID = authProfileID
    }

    private enum CodingKeys: String, CodingKey {
        case method, url, headers
        case bodyMode, rawBody, rawFormat, formData, urlEncoded, binaryFilePath
        case authProfileID
        case legacyBody = "body"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        method = try container.decodeIfPresent(HTTPMethod.self, forKey: .method) ?? .get
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        headers = try container.decodeIfPresent([APIHeader].self, forKey: .headers) ?? []
        authProfileID = try container.decodeIfPresent(UUID.self, forKey: .authProfileID)
        if let mode = try container.decodeIfPresent(APIBodyMode.self, forKey: .bodyMode) {
            bodyMode = mode
            rawBody = try container.decodeIfPresent(String.self, forKey: .rawBody) ?? ""
            rawFormat = try container.decodeIfPresent(APIRawFormat.self, forKey: .rawFormat) ?? .text
            formData = try container.decodeIfPresent([APIBodyField].self, forKey: .formData) ?? []
            urlEncoded = try container.decodeIfPresent([APIBodyField].self, forKey: .urlEncoded) ?? []
            binaryFilePath = try container.decodeIfPresent(String.self, forKey: .binaryFilePath)
        } else if let legacy = try container.decodeIfPresent(String.self, forKey: .legacyBody),
                  !legacy.isEmpty {
            // Pre-body-mode saved data carried a single raw string.
            if APIBodyParsing.looksLikeFormEncoded(legacy) {
                bodyMode = .urlEncoded
                urlEncoded = APIBodyParsing.parseFormPairs(legacy)
            } else {
                bodyMode = .raw
                rawBody = legacy
                let contentType = headers.first {
                    $0.enabled && $0.key.lowercased() == "content-type"
                }?.value
                rawFormat = APIRawFormat.detect(body: legacy, contentType: contentType)
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(method, forKey: .method)
        try container.encode(url, forKey: .url)
        try container.encode(headers, forKey: .headers)
        try container.encode(bodyMode, forKey: .bodyMode)
        try container.encode(rawBody, forKey: .rawBody)
        try container.encode(rawFormat, forKey: .rawFormat)
        try container.encode(formData, forKey: .formData)
        try container.encode(urlEncoded, forKey: .urlEncoded)
        try container.encodeIfPresent(binaryFilePath, forKey: .binaryFilePath)
        try container.encodeIfPresent(authProfileID, forKey: .authProfileID)
    }

    var trimmedURL: String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Accepts a bare host (localhost:3000/api) by defaulting it to http://.
    func resolvedURL() -> URL? {
        let trimmed = trimmedURL
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace }) else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url
        }
        return URL(string: "http://" + trimmed)
    }

    /// Enabled headers with blank keys dropped and values trimmed.
    var activeHeaders: [(key: String, value: String)] {
        headers.filter(\.enabled).compactMap { header in
            let key = header.key.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { return nil }
            let value = header.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return (key, value)
        }
    }

    /// Default title for a tab / saved request. Deliberately WITHOUT the method:
    /// every surface that shows this name paints a method badge next to it, so
    /// "POST intent.json" read as "POST POST intent.json".
    var suggestedName: String {
        let trimmed = trimmedURL
        let candidate = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let url = URL(string: candidate) else { return "新建请求" }
        let last = url.lastPathComponent
        if !last.isEmpty, last != "/" { return last }
        return url.host ?? "新建请求"
    }

    /// Drops a leading method token from a name produced by the older
    /// `suggestedName`, which baked the method in while every surface also draws
    /// a method badge — the two together read as "POST POST intent.json".
    static func strippingMethodPrefix(_ name: String) -> String {
        for method in HTTPMethod.allCases where name.hasPrefix(method.rawValue + " ") {
            let rest = name.dropFirst(method.rawValue.count + 1)
            if !rest.isEmpty { return String(rest) }
        }
        return name
    }
}

nonisolated struct APISavedRequest: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var spec: APIRequestSpec
}

/// A folder inside a collection; Postman collections import as this tree.
nonisolated struct APIFolder: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var requests: [APISavedRequest] = []
    var folders: [APIFolder] = []

    var requestCount: Int {
        requests.count + folders.reduce(0) { $0 + $1.requestCount }
    }
}

nonisolated struct APICollection: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var requests: [APISavedRequest]
    var folders: [APIFolder]

    init(id: UUID = UUID(), name: String, requests: [APISavedRequest] = [],
         folders: [APIFolder] = []) {
        self.id = id
        self.name = name
        self.requests = requests
        self.folders = folders
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, requests, folders
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "未命名集合"
        requests = try container.decodeIfPresent([APISavedRequest].self, forKey: .requests) ?? []
        folders = try container.decodeIfPresent([APIFolder].self, forKey: .folders) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(requests, forKey: .requests)
        try container.encode(folders, forKey: .folders)
    }

    var requestCount: Int {
        requests.count + folders.reduce(0) { $0 + $1.requestCount }
    }
}

nonisolated struct APIResponseHeader: Sendable, Equatable {
    let name: String
    let value: String
}

nonisolated struct APIResponse: Sendable {
    let statusCode: Int
    let statusText: String
    let headers: [APIResponseHeader]
    let body: Data
    let duration: TimeInterval
    let finalURL: URL?
    let mimeType: String?

    var contentType: String? {
        headers.first { $0.name.lowercased() == "content-type" }?.value
    }
}

nonisolated enum HTTPStatusText {
    private static let known: [Int: String] = [
        200: "OK", 201: "Created", 202: "Accepted", 204: "No Content",
        301: "Moved Permanently", 302: "Found", 304: "Not Modified",
        400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 409: "Conflict", 422: "Unprocessable Entity",
        429: "Too Many Requests", 500: "Internal Server Error",
        502: "Bad Gateway", 503: "Service Unavailable", 504: "Gateway Timeout",
    ]

    static func text(for code: Int) -> String {
        if let known = known[code] { return known }
        let fallback = HTTPURLResponse.localizedString(forStatusCode: code)
        return fallback.isEmpty ? "" : fallback.capitalized
    }
}

/// Shared body sniffing / form-pair parsing for the cURL parser, Postman
/// importer and legacy persisted requests.
nonisolated enum APIBodyParsing {
    static func looksLikeJSON(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first == "{" || first == "[" else { return false }
        return (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8),
                                                  options: [.fragmentsAllowed])) != nil
    }

    static func looksLikeFormEncoded(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return false }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("<") {
            return false
        }
        return trimmed.split(separator: "&", omittingEmptySubsequences: true)
            .contains { $0.contains("=") }
    }

    static func parseFormPairs(_ raw: String, plusMeansSpace: Bool = true) -> [APIBodyField] {
        raw.split(separator: "&", omittingEmptySubsequences: true).map { part in
            let pair = String(part)
            let key: String
            let value: String
            if let eq = pair.firstIndex(of: "=") {
                key = String(pair[..<eq])
                value = String(pair[pair.index(after: eq)...])
            } else {
                key = pair
                value = ""
            }
            return APIBodyField(enabled: true,
                                key: decodeComponent(key, plusMeansSpace: plusMeansSpace),
                                value: decodeComponent(value, plusMeansSpace: plusMeansSpace))
        }
    }

    /// `+` is a space only inside an `application/x-www-form-urlencoded` PAYLOAD.
    /// In a URL query it is a literal (phone numbers, base64 tokens), so decoding
    /// it as a space there would rewrite `?q=C++` into `?q=C%20%20` on the next
    /// Params round-trip and send a different request than the user typed.
    static func decodeComponent(_ text: String, plusMeansSpace: Bool = true) -> String {
        let source = plusMeansSpace ? text.replacingOccurrences(of: "+", with: " ") : text
        return source.removingPercentEncoding ?? text
    }
}

/// URL query string ↔ key-value rows, the Apifox-style Params tab. Operates on
/// the raw text so a half-typed URL keeps working.
nonisolated enum APIQueryParams {
    /// The `?` that starts the query — ignored when a fragment comes first.
    static func separatorIndex(in url: String) -> String.Index? {
        guard let question = url.firstIndex(of: "?") else { return nil }
        if let hash = url.firstIndex(of: "#"), hash < question { return nil }
        return question
    }

    static func base(_ url: String) -> String {
        guard let index = separatorIndex(in: url) else { return url }
        return String(url[..<index])
    }

    static func parse(from url: String) -> [APIBodyField] {
        guard let index = separatorIndex(in: url) else { return [] }
        let after = String(url[url.index(after: index)...])
        let query = after.split(separator: "#", omittingEmptySubsequences: false).first.map(String.init) ?? after
        guard !query.isEmpty else { return [] }
        return APIBodyParsing.parseFormPairs(query, plusMeansSpace: false)
    }

    /// Rebuilds `head?query`, dropping the old query and keeping the fragment.
    static func apply(_ fields: [APIBodyField], to url: String) -> String {
        var head = url
        var fragment = ""
        if let index = separatorIndex(in: url) {
            head = String(url[..<index])
            let after = String(url[url.index(after: index)...])
            if let hash = after.firstIndex(of: "#") {
                fragment = String(after[hash...])
            }
        } else if let hash = head.firstIndex(of: "#") {
            fragment = String(head[hash...])
            head = String(head[..<hash])
        }
        let pairs = fields.filter { $0.enabled && !$0.key.isEmpty }
            .map { (key: $0.key, value: $0.value) }
        guard !pairs.isEmpty else { return head + fragment }
        return head + "?" + FormEncoding.encodeQueryPairs(pairs: pairs) + fragment
    }

    static func count(in url: String) -> Int {
        parse(from: url).filter { !$0.key.isEmpty }.count
    }
}

/// Order-preserving JSON pretty / minify used by the request-body editor. The
/// text is tokenized by hand (never through NSDictionary) so key order and
/// number formatting survive a format pass.
nonisolated enum APIJSONFormatting {
    static func isValid(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8),
                                                  options: [.fragmentsAllowed])) != nil
    }

    static func pretty(_ text: String, indent: String = "  ") -> String? {
        guard isValid(text), let tokens = tokenize(text) else { return nil }
        var out = ""
        var depth = 0
        var pendingNewline = false
        var previous: String?
        for token in tokens {
            let isClose = token == "}" || token == "]"
            if isClose {
                depth -= 1
                if previous != "{" && previous != "[" {
                    out += "\n" + String(repeating: indent, count: max(depth, 0))
                }
                out += token
                pendingNewline = false
            } else {
                if pendingNewline {
                    out += "\n" + String(repeating: indent, count: max(depth, 0))
                }
                out += token
                pendingNewline = false
            }
            switch token {
            case "{", "[":
                depth += 1
                pendingNewline = true
            case ",":
                pendingNewline = true
            case ":":
                out += " "
            default:
                break
            }
            previous = token
        }
        return out
    }

    static func minified(_ text: String) -> String? {
        guard isValid(text), let tokens = tokenize(text) else { return nil }
        var out = ""
        for token in tokens {
            out += (token == ":") ? ":" : token
        }
        return out
    }

    private static func tokenize(_ text: String) -> [String]? {
        let punctuation: Set<Character> = ["{", "}", "[", "]", ",", ":"]
        var tokens: [String] = []
        var current = ""
        var inString = false
        var escaped = false

        func flush() {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }

        for ch in text {
            if inString {
                current.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                continue
            }
            if ch == "\"" {
                flush()
                inString = true
                current.append(ch)
                continue
            }
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                flush()
                continue
            }
            if punctuation.contains(ch) {
                flush()
                tokens.append(String(ch))
                continue
            }
            current.append(ch)
        }
        if inString { return nil }
        flush()
        return tokens
    }
}

/// Percent-encoding with encodeURIComponent semantics (RFC 3986 unreserved
/// characters only) — form bodies and Postman query params need this.
nonisolated enum FormEncoding {
    private static let allowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return set
    }()

    static func encode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    static func encodeQueryPairs(pairs: [(key: String, value: String)]) -> String {
        pairs.filter { !$0.key.isEmpty || !$0.value.isEmpty }
            .map { "\(encode($0.key))=\(encode($0.value))" }
            .joined(separator: "&")
    }
}

/// Simple text-only multipart/form-data builder shared by the cURL parser and
/// the Postman importer (file uploads are skipped with a warning).
nonisolated enum MultipartForm {
    struct Built {
        let body: String
        let contentType: String
    }

    static func build(fields: [(name: String, value: String)]) -> Built? {
        guard !fields.isEmpty else { return nil }
        let boundary = "----JJTypeBoundary" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var body = ""
        for field in fields {
            body += "--\(boundary)\r\n"
            body += "Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n"
            body += field.value
            body += "\r\n"
        }
        body += "--\(boundary)--\r\n"
        return Built(body: body, contentType: "multipart/form-data; boundary=\(boundary)")
    }
}
