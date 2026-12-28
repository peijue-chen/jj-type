//
//  CurlParser.swift
//  jj-type
//
//  Turns a pasted curl command into an APIRequestSpec: shell-style tokenizing
//  (single/double quotes, $'...' ANSI-C strings, backslash line continuations)
//  plus the options that carry request data (-X, -H, -d, --data-urlencode,
//  --json, -u, -A, -e, -b, -F, -G, --url). Unknown flags are ignored and
//  file uploads are skipped with a warning instead of failing the parse.
//

import Foundation

nonisolated struct CurlParseResult: Sendable {
    let spec: APIRequestSpec
    let warnings: [String]
}

nonisolated enum CurlParseError: LocalizedError {
    case empty
    case notCurl
    case missingURL

    var errorDescription: String? {
        switch self {
        case .empty: return "请粘贴 curl 命令"
        case .notCurl: return "无法识别：内容需要是以 curl 开头的命令，或一个 http(s) URL"
        case .missingURL: return "curl 命令中缺少 URL"
        }
    }
}

nonisolated enum CurlParser {
    static func parse(_ input: String) throws -> CurlParseResult {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CurlParseError.empty }
        var tokens = tokenize(trimmed)
        if let first = tokens.first, first == "$" || first == ">" {
            tokens.removeFirst()
        }
        guard let firstToken = tokens.first else { throw CurlParseError.empty }
        let lower = firstToken.lowercased()
        let args: [String]
        if lower == "curl" || lower.hasSuffix("/curl") || lower == "curl.exe" {
            args = Array(tokens.dropFirst())
        } else if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            args = tokens
        } else {
            throw CurlParseError.notCurl
        }

        var explicitMethod: HTTPMethod?
        var url: String?
        var headers: [APIHeader] = []
        var dataParts: [String] = []
        var formFields: [(name: String, value: String)] = []
        var warnings: [String] = []
        var forceGet = false
        var jsonMode = false

        func appendHeader(_ raw: String) {
            guard let colon = raw.firstIndex(of: ":") else {
                warnings.append("已忽略缺少「:」的请求头：\(raw)")
                return
            }
            let key = raw[..<colon].trimmingCharacters(in: .whitespaces)
            let value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { return }
            // curl treats `-H "X-Tag:"` (empty value) as REMOVE the header, not
            // send it empty — sending an empty one changes the request.
            if value.isEmpty {
                warnings.append("已忽略空值请求头「\(key)」：curl 的 `-H \"\(key):\"` 表示删除该头")
                return
            }
            headers.append(APIHeader(enabled: true, key: key, value: value))
        }

        func appendForm(_ raw: String, treatsFileSyntax: Bool) {
            guard let eq = raw.firstIndex(of: "=") else { return }
            let key = String(raw[..<eq])
            let value = String(raw[raw.index(after: eq)...])
            if treatsFileSyntax, value.hasPrefix("@") || value.hasPrefix("<") {
                warnings.append("已忽略文件上传字段「\(key)」：\(value)")
                return
            }
            formFields.append((name: key, value: value))
        }

        func urlEncodedDataArgument(_ raw: String) -> String {
            if let eq = raw.firstIndex(of: "=") {
                let name = String(raw[..<eq])
                let value = String(raw[raw.index(after: eq)...])
                return "\(name)=\(FormEncoding.encode(value))"
            }
            return FormEncoding.encode(raw)
        }

        func parseMethod(_ raw: String) -> HTTPMethod? {
            HTTPMethod(rawValue: raw.trimmingCharacters(in: .whitespaces).uppercased())
        }

        /// `-X PROPFIND` / `-X TRACE` are real methods this simple client has no
        /// enum case for; silently degrading them to GET/POST sends something the
        /// user did not ask for, so say so.
        func applyMethod(_ raw: String) {
            if let m = parseMethod(raw) {
                explicitMethod = m
            } else {
                explicitMethod = nil
                warnings.append("暂不支持方法「\(raw.uppercased())」，已改由 -d/-I 推断（GET / POST）")
            }
        }

        func appendCookie(_ raw: String) {
            let value = raw.trimmingCharacters(in: .whitespaces)
            // `-b name=value` is a Cookie header; `-b cookies.txt` names a jar
            // FILE, and pasting the path as a header silently breaks auth.
            guard value.contains("=") else {
                warnings.append("已忽略 Cookie 参数「\(value)」：不读取 cookie 文件，请改为粘贴浏览器里的完整 Cookie 头")
                return
            }
            appendHeader("Cookie: " + value)
        }

        func basicAuthorization(_ raw: String) -> String {
            let credentials = raw.contains(":") ? raw : raw + ":"
            let encoded = Data(credentials.utf8).base64EncodedString()
            return "Basic \(encoded)"
        }

        var index = 0
        while index < args.count {
            let token = args[index]
            func nextValue() -> String? {
                guard index + 1 < args.count else { return nil }
                index += 1
                return args[index]
            }

            if token == "--" {
                index += 1
                if url == nil, index < args.count {
                    url = args[index]
                    index += 1
                }
                continue
            }

            if token.hasPrefix("--") {
                var name = token
                var inlineValue: String?
                if let eq = token.firstIndex(of: "=") {
                    name = String(token[..<eq])
                    inlineValue = String(token[token.index(after: eq)...])
                }
                func value() -> String? {
                    if let inlineValue { return inlineValue }
                    return nextValue()
                }
                switch name {
                case "--request":
                    if let m = value() { applyMethod(m) }
                case "--header":
                    if let v = value() { appendHeader(v) }
                case "--data", "--data-raw", "--data-binary", "--data-ascii":
                    if let v = value() { dataParts.append(v) }
                case "--data-urlencode":
                    if let v = value() { dataParts.append(urlEncodedDataArgument(v)) }
                case "--json":
                    if let v = value() {
                        jsonMode = true
                        dataParts.append(v)
                    }
                case "--url":
                    if let v = value() { url = v }
                case "--user":
                    if let v = value() { appendHeader("Authorization: " + basicAuthorization(v)) }
                case "--user-agent":
                    if let v = value() { appendHeader("User-Agent: " + v) }
                case "--referer":
                    if let v = value() { appendHeader("Referer: " + v) }
                case "--cookie":
                    if let v = value() { appendCookie(v) }
                case "--form":
                    if let v = value() { appendForm(v, treatsFileSyntax: true) }
                case "--form-string":
                    if let v = value() { appendForm(v, treatsFileSyntax: false) }
                case "--get":
                    forceGet = true
                case "--head":
                    explicitMethod = .head
                case "--proxy", "--connect-timeout", "--max-time", "--retry", "--retry-delay",
                     "--cacert", "--cert", "--key", "--resolve", "--output", "--write-out",
                     "--interface", "--limit-rate", "--proxy-user", "--oauth2-bearer":
                    _ = value()
                default:
                    // Unknown long flag: ignore without swallowing the next token.
                    break
                }
                index += 1
                continue
            }

            if token.hasPrefix("-"), token.count > 1 {
                let body = String(token.dropFirst())
                let flag = body.first!
                let attached = String(body.dropFirst())
                func shortValue() -> String? {
                    if !attached.isEmpty { return attached }
                    return nextValue()
                }
                switch flag {
                case "X":
                    if let m = shortValue() { applyMethod(m) }
                case "H":
                    if let v = shortValue() { appendHeader(v) }
                case "d":
                    if let v = shortValue() { dataParts.append(v) }
                case "u":
                    if let v = shortValue() { appendHeader("Authorization: " + basicAuthorization(v)) }
                case "A":
                    if let v = shortValue() { appendHeader("User-Agent: " + v) }
                case "e":
                    if let v = shortValue() { appendHeader("Referer: " + v) }
                case "b":
                    if let v = shortValue() { appendCookie(v) }
                case "F":
                    if let v = shortValue() { appendForm(v, treatsFileSyntax: true) }
                case "G":
                    forceGet = true
                case "I":
                    explicitMethod = .head
                case "m", "o", "w", "x", "U":
                    _ = shortValue()
                default:
                    // Clusters like -sSL / -k / -i: no argument, ignore.
                    break
                }
                index += 1
                continue
            }

            if !token.isEmpty, Self.looksLikeURL(token) {
                url = token
            } else if url == nil, !token.isEmpty {
                // Kept only as a fallback: an unhandled value-taking option
                // (`--cookie-jar cj.txt https://api.x`) used to make the jar path
                // become the request URL and the real address be dropped.
                url = token
            }
            index += 1
        }

        guard let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty else {
            throw CurlParseError.missingURL
        }

        var mode: APIBodyMode = .none
        var rawBody = ""
        var rawFormat: APIRawFormat = .text
        var formDataFields: [APIBodyField] = []
        var urlEncodedFields: [APIBodyField] = []
        var binaryFilePath: String?
        var queryData = ""
        let hasAccept = headers.contains { $0.key.lowercased() == "accept" }

        if !formFields.isEmpty && !dataParts.isEmpty {
            // curl lets both coexist (the `-d` payload becomes the body and the
            // form fields are ignored); showing a body that is not what -F said
            // would be a silent rewrite, so keep -d and report the drop.
            warnings.append("同时存在 -F 与 -d：以 -d 请求体为准，已忽略 \(formFields.count) 个表单字段")
        }
        if !formFields.isEmpty && dataParts.isEmpty {
            formDataFields = formFields.map { APIBodyField(enabled: true, key: $0.name, value: $0.value) }
            mode = .formData
            queryData = FormEncoding.encodeQueryPairs(
                pairs: formFields.map { (key: $0.name, value: $0.value) })
        } else if !dataParts.isEmpty {
            let joined = dataParts.joined(separator: "&")
            queryData = joined
            if dataParts.count > 1, dataParts.contains(where: { Self.fileReference($0) != nil }) {
                warnings.append("多段请求体里的 @文件 引用未展开，已按文本发送")
            }
            if dataParts.count == 1, let file = Self.fileReference(joined) {
                // curl's `-d @payload.json` / `--data-binary <payload.json` reads
                // the FILE, so the request lands in Binary mode rather than
                // sending the path as a literal body.
                mode = .binary
                binaryFilePath = file
                queryData = ""
                warnings.append("请求体来自文件，已切换为 Binary 模式：\(file)")
            } else if jsonMode {
                rawBody = joined
                rawFormat = .json
                mode = .raw
                if !hasAccept {
                    headers.append(APIHeader(enabled: true, key: "Accept", value: "application/json"))
                }
            } else {
                let explicitType = headers.first { $0.key.lowercased() == "content-type" }?.value
                if let explicitType {
                    let lower = explicitType.lowercased()
                    if lower.contains("x-www-form-urlencoded"),
                       APIBodyParsing.looksLikeFormEncoded(joined) {
                        urlEncodedFields = APIBodyParsing.parseFormPairs(joined)
                        mode = .urlEncoded
                    } else {
                        rawBody = joined
                        rawFormat = APIRawFormat.detect(body: joined, contentType: explicitType)
                        mode = .raw
                    }
                } else if APIBodyParsing.looksLikeFormEncoded(joined) {
                    urlEncodedFields = APIBodyParsing.parseFormPairs(joined)
                    mode = .urlEncoded
                } else {
                    rawBody = joined
                    rawFormat = APIRawFormat.detect(body: joined, contentType: nil)
                    mode = .raw
                }
            }
        }

        var finalURL = rawURL
        if forceGet {
            if !queryData.isEmpty {
                finalURL += (rawURL.contains("?") ? "&" : "?") + Self.encodedQueryData(queryData)
            }
            mode = .none
            rawBody = ""
            formDataFields = []
            urlEncodedFields = []
        }

        let method: HTTPMethod
        if let explicitMethod {
            method = explicitMethod
        } else if forceGet {
            method = .get
        } else if !formFields.isEmpty || !dataParts.isEmpty || jsonMode {
            method = .post
        } else {
            method = .get
        }

        let spec = APIRequestSpec(method: method, url: finalURL, headers: headers,
                                  bodyMode: mode, rawBody: rawBody, rawFormat: rawFormat,
                                  formData: formDataFields, urlEncoded: urlEncodedFields,
                                  binaryFilePath: binaryFilePath)
        return CurlParseResult(spec: spec, warnings: warnings)
    }

    /// Keeps query delimiters (`=`, `&`) and existing percent-escapes intact
    /// while encoding spaces / non-ASCII so `-G -d` still yields a valid URL.
    private static let queryAllowed: CharacterSet = {
        CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?%")
    }()

    /// A positional argument that is unmistakably a request address.
    private static func looksLikeURL(_ token: String) -> Bool {
        let lower = token.lowercased()
        return lower.contains("://") || lower.hasPrefix("www.")
    }

    /// curl's file-reference syntax for data arguments: `@path` (strip a
    /// trailing newline) and `<path` (verbatim). `@@path` escapes a literal `@`.
    private static func fileReference(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("@@"), text.count > 2 { return nil }
        if text.hasPrefix("@"), text.count > 1 { return String(text.dropFirst()) }
        if text.hasPrefix("<"), text.count > 1 { return String(text.dropFirst()) }
        return nil
    }

    private static func encodedQueryData(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? raw
    }

    // MARK: - Shell-style tokenizer

    private static func tokenize(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasToken = false
        var i = input.startIndex
        let end = input.endIndex

        /// ANSI-C numeric escapes: `x` (2 hex digits), `u` (4), `U` (8), or an
        /// octal digit starting the 3-digit run. Answering every unknown escape
        /// with the bare letter leaked the digits as literal text into the body.
        func appendNumericEscape(kind: Character, at start: inout String.Index) {
            let octal = "01234567".contains(kind)
            let charset: Set<Character> = Set(octal ? Array("01234567") : Array("0123456789abcdefABCDEF"))
            let budget = octal ? 3 : (kind == "x" ? 2 : (kind == "u" ? 4 : 8))
            var text = octal ? String(kind) : ""
            var probe = start
            while text.count < budget, probe < end, charset.contains(input[probe]) {
                text.append(input[probe])
                probe = input.index(after: probe)
            }
            guard let code = Int(text, radix: octal ? 8 : 16), let scalar = Unicode.Scalar(code) else {
                current.append(kind)
                return
            }
            current.append(Character(scalar))
            start = probe
        }

        func flush() {
            if hasToken {
                tokens.append(current)
                current = ""
                hasToken = false
            }
        }

        while i < end {
            let ch = input[i]
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                flush()
                i = input.index(after: i)
                continue
            }
            hasToken = true

            if ch == "\\" {
                let next = input.index(after: i)
                guard next < end else {
                    current.append(ch)
                    i = next
                    continue
                }
                let escaped = input[next]
                if escaped == "\n" || escaped == "\r" {
                    // A line continuation joins the two physical lines: it must
                    // not open a token, or the following whitespace flushes an
                    // empty argument that then gets read as the URL.
                    i = next
                    if escaped == "\r" {
                        let after = input.index(after: next)
                        if after < end, input[after] == "\n" { i = after }
                    }
                    i = input.index(after: i)
                    // A continuation between arguments must not open a token, but
                    // one in the MIDDLE of an argument must keep it alive —
                    // clearing the flag there dropped `q=hello\`↵`world` entirely
                    // (the text survived in `current` yet never reached `tokens`).
                    if current.isEmpty { hasToken = false }
                    continue
                }
                current.append(escaped)
                i = input.index(after: next)
                continue
            }

            if ch == "'" {
                i = input.index(after: i)
                while i < end, input[i] != "'" {
                    current.append(input[i])
                    i = input.index(after: i)
                }
                if i < end { i = input.index(after: i) }
                continue
            }

            if ch == "$" {
                let next = input.index(after: i)
                if next < end, input[next] == "'" {
                    i = input.index(after: next)
                    while i < end, input[i] != "'" {
                        if input[i] == "\\", input.index(after: i) < end {
                            let escaped = input[input.index(after: i)]
                            i = input.index(after: input.index(after: i))
                            switch escaped {
                            case "n": current.append("\n")
                            case "t": current.append("\t")
                            case "r": current.append("\r")
                            case "\\": current.append("\\")
                            case "'": current.append("'")
                            case "\"": current.append("\"")
                            case "x", "u", "U", "0", "1", "2", "3", "4", "5", "6", "7":
                                appendNumericEscape(kind: escaped, at: &i)
                            default: current.append(escaped)
                            }
                            continue
                        }
                        current.append(input[i])
                        i = input.index(after: i)
                    }
                    if i < end { i = input.index(after: i) }
                    continue
                }
                current.append(ch)
                i = input.index(after: i)
                continue
            }

            if ch == "\"" {
                i = input.index(after: i)
                while i < end, input[i] != "\"" {
                    if input[i] == "\\", input.index(after: i) < end {
                        let escaped = input[input.index(after: i)]
                        switch escaped {
                        case "\"": current.append("\"")
                        case "\\": current.append("\\")
                        case "$": current.append("$")
                        case "`": current.append("`")
                        case "n": current.append("\n")
                        case "t": current.append("\t")
                        case "r": current.append("\r")
                        case "\n": break // line continuation inside double quotes
                        default:
                            current.append("\\")
                            current.append(escaped)
                        }
                        i = input.index(after: input.index(after: i))
                        continue
                    }
                    current.append(input[i])
                    i = input.index(after: i)
                }
                if i < end { i = input.index(after: i) }
                continue
            }

            current.append(ch)
            i = input.index(after: i)
        }
        flush()
        return tokens
    }
}
