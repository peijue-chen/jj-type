//
//  APIRequestExporter.swift
//  jj-type
//
//  Pure, nonisolated code generation for the API client (feature B-2): render a
//  request — with its resolved authentication and custom headers folded in — as
//  a cURL shell command, a Python `requests` snippet, or a JavaScript `fetch`
//  call. A single `redact` switch drives secret handling:
//    · redact = true  (DEFAULT) — secrets become shell placeholders ("<YOUR_TOKEN>")
//      or, in code, an environment lookup (`os.environ["…"]` / `process.env.…`),
//      so an exported snippet is safe to paste into a repo or share.
//    · redact = false — the real Keychain value is inlined.
//  Escaping is per-language: POSIX single-quote wrapping for shell (the `'\''`
//  idiom), and quoted/escaped string literals for Python and JS.
//

import Foundation

nonisolated enum APIExportLanguage: String, CaseIterable, Sendable {
    case curl
    case python
    case javascript

    var displayName: String {
        switch self {
        case .curl: return "cURL"
        case .python: return "Python"
        case .javascript: return "JavaScript"
        }
    }

    var fileExtension: String {
        switch self {
        case .curl: return "sh"
        case .python: return "py"
        case .javascript: return "js"
        }
    }

    var symbol: String {
        switch self {
        case .curl: return "terminal"
        case .python: return "chevron.left.forwardslash.chevron.right"
        case .javascript: return "curlybraces"
        }
    }
}

extension APIRequestExporter {
    /// One-call entry the UI uses: build the effective request from the spec +
    /// resolved auth, then render in the chosen language with redaction.
    static func render(_ language: APIExportLanguage,
                       spec: APIRequestSpec,
                       injections: [APIAuthInjection],
                       redact: Bool) -> String {
        let request = effective(spec: spec, injections: injections)
        switch language {
        case .curl: return curl(request, redact: redact)
        case .python: return python(request, redact: redact)
        case .javascript: return javascript(request, redact: redact)
        }
    }
}

nonisolated struct ExportField: Sendable {
    let name: String
    /// Literal prefix carried into the value ("Bearer ", or a plain header value).
    let prefix: String
    /// The secret; nil means the field is fully literal (no redaction possible).
    let secret: String?
    /// Environment-variable name for the redacted code form.
    let envVar: String
    /// Shell placeholder for the redacted form.
    let placeholder: String

    var isSecret: Bool { secret != nil }
    var realValue: String { prefix + (secret ?? "") }
    var redactedValue: String { prefix + placeholder }

    init(name: String, prefix: String, secret: String?, envVar: String, placeholder: String) {
        self.name = name
        self.prefix = prefix
        self.secret = secret
        self.envVar = envVar
        self.placeholder = placeholder
    }

    init(_ injection: APIAuthInjection) {
        self.init(name: injection.name, prefix: injection.prefix, secret: injection.secret,
                  envVar: injection.envVar, placeholder: injection.placeholder)
    }

    static func literal(name: String, value: String) -> ExportField {
        ExportField(name: name, prefix: value, secret: nil, envVar: "", placeholder: "")
    }

    /// A user-entered header that carries credential material. It stays literal for
    /// unredacted exports, but redacted exports must hide it just like a profile secret.
    static func sensitiveHeader(name: String, value: String) -> ExportField {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let suffix = trimmedName.uppercased().map { character -> String in
            if character.isLetter || character.isNumber { return String(character) }
            return "_"
        }.joined()
        let env = "JJ_HEADER_" + (suffix.isEmpty ? "SECRET" : suffix)
        let placeholder = "<YOUR_\(suffix.isEmpty ? "SECRET" : suffix)>"
        var prefix = ""
        var secret = value
        for scheme in ["Bearer ", "Basic ", "Token "] where value.lowercased().hasPrefix(scheme.lowercased()) {
            prefix = String(value.prefix(scheme.count))
            secret = String(value.dropFirst(scheme.count))
            break
        }
        return ExportField(name: trimmedName, prefix: prefix, secret: secret,
                           envVar: env, placeholder: placeholder)
    }
}

nonisolated enum ExportBody: Sendable {
    case none
    case raw(text: String, contentType: String)
    case urlEncoded(pairs: [(key: String, value: String)])
    case form(fields: [(name: String, value: String)])
    case binary(path: String)
}

nonisolated struct ExportableRequest: Sendable {
    var method: HTTPMethod
    var url: String
    var headers: [ExportField]
    var query: [ExportField]
    var body: ExportBody
}

nonisolated enum APIRequestExporter {

    // MARK: - Effective request

    /// Folds the spec plus auth injections into one export shape: user headers
    /// first, then auth headers that do not shadow a user-set name (mirrors the
    /// executor), auth query kept separate so each language can use its own
    /// param channel, and the body resolved to a text form.
    static func effective(spec: APIRequestSpec, injections: [APIAuthInjection]) -> ExportableRequest {
        var headerFields: [ExportField] = spec.activeHeaders.map { header in
            if !header.value.isEmpty, isSensitiveHeaderName(header.key) {
                return ExportField.sensitiveHeader(name: header.key, value: header.value)
            }
            return ExportField.literal(name: header.key, value: header.value)
        }
        let seen = Set(spec.activeHeaders.map { $0.key.lowercased() })
        for injection in injections where injection.target == .header {
            guard !seen.contains(injection.name.lowercased()) else { continue }
            headerFields.append(ExportField(injection))
        }

        let queryFields = injections.filter { $0.target == .query }.map { ExportField($0) }

        var body = ExportBody.none
        switch spec.bodyMode {
        case .none:
            body = .none
        case .raw:
            if !spec.rawBody.isEmpty {
                body = .raw(text: spec.rawBody, contentType: spec.rawFormat.contentType)
            }
        case .urlEncoded:
            let pairs = spec.urlEncoded
                .filter { $0.enabled && !$0.key.isEmpty }
                .map { (key: $0.key, value: $0.value) }
            if !pairs.isEmpty { body = .urlEncoded(pairs: pairs) }
        case .formData:
            let fields = spec.formData
                .filter { $0.enabled && !$0.key.isEmpty }
                .map { (name: $0.key, value: $0.value) }
            if !fields.isEmpty { body = .form(fields: fields) }
        case .binary:
            let path = spec.binaryFilePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !path.isEmpty { body = .binary(path: path) }
        }

        // A raw body carries a Content-Type the executor would infer; make the
        // export self-contained by adding it when the user did not set one. The
        // structured modes (form / url-encoded / binary) are typed automatically
        // by every target language, so they are left alone.
        let needsContentType: String?
        if case .raw(_, let contentType) = body,
           !headerFields.contains(where: { $0.name.lowercased() == "content-type" }) {
            needsContentType = contentType
        } else {
            needsContentType = nil
        }
        if let contentType = needsContentType {
            headerFields.append(ExportField.literal(name: "Content-Type", value: contentType))
        }

        // Keep the user's own text when it already carries a scheme (percent
        // encoding, ordering); otherwise default a bare host to http:// exactly
        // like APIExecutor.resolvedURL, so the exported command actually runs.
        let trimmed = spec.trimmedURL
        let lower = trimmed.lowercased()
        let exportURL = (lower.hasPrefix("http://") || lower.hasPrefix("https://"))
            ? trimmed
            : (spec.resolvedURL()?.absoluteString ?? trimmed)

        return ExportableRequest(method: spec.method,
                                 url: exportURL,
                                 headers: headerFields,
                                 query: queryFields,
                                 body: body)
    }

    /// Whether a user header name is likely to contain credential material. Kept
    /// deliberately broader than `APIImportSecrets` (which must not change what is
    /// sent): redaction is allowed to hide anything suspicious-looking.
    nonisolated static func isSensitiveHeaderName(_ raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let exact: Set<String> = [
            "authorization", "proxy-authorization", "cookie", "set-cookie",
            "x-api-key", "x-apikey", "apikey", "api-key", "x-auth-token", "auth-token",
            "authtoken", "x-access-token", "x-refresh-token", "x-goog-api-key",
            "x-amz-security-token", "x-amz-credential", "x-amz-signature", "x-csrf-token",
        ]
        if exact.contains(name) { return true }
        let compact = name.replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        return compact.contains("token") || compact.contains("secret")
            || compact.contains("apikey") || compact.contains("authorization")
            || compact.contains("cookie")
    }

    // MARK: - cURL

    static func curl(_ request: ExportableRequest, redact: Bool) -> String {
        // Each argument becomes its own backslash-continued line; joining with
        // " \\\n  " means no trailing continuation to strip afterwards.
        var parts: [String] = ["curl -X \(request.method.rawValue)"]
        let url = curlURL(request.url, query: request.query, redact: redact)
        parts.append("'\(shellEscape(url))'")
        for field in request.headers {
            parts.append("--header '\(shellEscape(field.name + ": " + curlValue(field, redact: redact)))'")
        }
        switch request.body {
        case .none:
            break
        case .raw(let text, _):
            parts.append("--data-raw '\(shellEscape(text))'")
        case .urlEncoded(let pairs):
            for pair in pairs {
                parts.append("--data-urlencode '\(shellEscape(pair.key + "=" + pair.value))'")
            }
        case .form(let fields):
            for field in fields {
                parts.append("-F '\(shellEscape(field.name + "=" + field.value))'")
            }
        case .binary(let path):
            parts.append("--data-binary '@\(shellEscape(path))'")
        }
        return parts.joined(separator: " \\\n  ")
    }

    private static func curlValue(_ field: ExportField, redact: Bool) -> String {
        if !field.isSecret { return field.prefix }
        return redact ? field.redactedValue : field.realValue
    }

    private static func curlURL(_ base: String, query: [ExportField], redact: Bool) -> String {
        // Insert before any #fragment; appending after it made the auth parameter
        // part of the fragment (never sent) and put the real key in the wrong place.
        let parts = base.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        var url = String(parts[0])
        let fragment = parts.count > 1 ? "#" + parts[1] : ""
        for field in query {
            let separator: String
            if url.hasSuffix("?") || url.hasSuffix("&") { separator = "" }
            else { separator = url.contains("?") ? "&" : "?" }
            let name = FormEncoding.encode(field.name)
            let value: String
            if !field.isSecret {
                value = FormEncoding.encode(field.prefix)
            } else if redact {
                value = field.placeholder
            } else {
                value = FormEncoding.encode(field.realValue)
            }
            url += separator + name + "=" + value
        }
        return url + fragment
    }

    // MARK: - Python

    static func python(_ request: ExportableRequest, redact: Bool) -> String {
        var usesEnv = false
        for field in request.headers where field.isSecret && redact { usesEnv = true }
        for field in request.query where field.isSecret && redact { usesEnv = true }

        var out = "import requests\n"
        if usesEnv { out += "import os\n" }
        out += "\n"
        out += "url = \(pyString(request.url))\n"

        if !request.headers.isEmpty {
            out += "headers = {\n"
            for field in request.headers {
                out += "    \(pyString(field.name)): \(pythonValue(field, redact: redact)),\n"
            }
            out += "}\n"
        }
        if !request.query.isEmpty {
            out += "params = {\n"
            for field in request.query {
                out += "    \(pyString(field.name)): \(pythonValue(field, redact: redact)),\n"
            }
            out += "}\n"
        }

        var callArgs = [pyString(request.method.rawValue)]
        callArgs.append("url")
        if !request.headers.isEmpty { callArgs.append("headers=headers") }
        if !request.query.isEmpty { callArgs.append("params=params") }
        let bodyArgs = pythonBody(request.body)
        callArgs.append(contentsOf: bodyArgs)

        out += "\nresponse = requests.request(" + callArgs.joined(separator: ", ") + ")\n"
        out += "print(response.status_code)\n"
        out += "print(response.text)\n"
        return out
    }

    private static func pythonValue(_ field: ExportField, redact: Bool) -> String {
        if !field.isSecret { return pyString(field.prefix) }
        if !redact { return pyString(field.realValue) }
        let env = "os.environ[\(pyString(field.envVar))]"
        if field.prefix.isEmpty { return env }
        return "\(pyString(field.prefix)) + \(env)"
    }

    private static func pythonBody(_ body: ExportBody) -> [String] {
        switch body {
        case .none:
            return []
        case .raw(let text, _):
            return ["data=\(pyString(text))"]
        case .urlEncoded(let pairs):
            return ["data=\(pyDict(pairs.map { ($0.key, $0.value) }))"]
        case .form(let fields):
            // requests has no first-class text-only multipart; `files` with a
            // (None, value) tuple is the documented way to send a plain field.
            let entries = fields.map { "\(pyString($0.name)): (None, \(pyString($0.value)))" }
            return ["files={" + entries.joined(separator: ", ") + "}"]
        case .binary(let path):
            return ["data=open(\(pyString(path)), \"rb\").read()"]
        }
    }

    private static func pyDict(_ pairs: [(String, String)]) -> String {
        guard !pairs.isEmpty else { return "{}" }
        let entries = pairs.map { "\(pyString($0.0)): \(pyString($0.1))" }
        return "{" + entries.joined(separator: ", ") + "}"
    }

    // MARK: - JavaScript

    static func javascript(_ request: ExportableRequest, redact: Bool) -> String {
        var out = ""
        let usesBinary: Bool
        if case .binary = request.body { usesBinary = true } else { usesBinary = false }
        if usesBinary {
            out += "const fs = require(\"fs\");\n\n"
        }
        // Wrap in an async IIFE: a saved .js file is CommonJS by default, where a
        // top-level `await` is a syntax error (and `require` is unavailable in ESM).
        out += "(async () => {\n"

        if request.query.isEmpty {
            out += "const url = \(jsString(request.url));\n"
        } else {
            out += "const url = new URL(\(jsString(request.url)));\n"
            for field in request.query {
                out += "url.searchParams.append(\(jsString(field.name)), \(jsValue(field, redact: redact)));\n"
            }
        }

        if !request.headers.isEmpty {
            out += "const headers = {\n"
            for field in request.headers {
                out += "  \(jsString(field.name)): \(jsValue(field, redact: redact)),\n"
            }
            out += "};\n"
        }

        let bodyExpr = jsBody(request.body, redact: redact)

        out += "\nconst response = await fetch(url, {\n"
        out += "  method: \(jsString(request.method.rawValue)),\n"
        if !request.headers.isEmpty { out += "  headers,\n" }
        if let bodyExpr { out += "  body: \(bodyExpr),\n" }
        out += "});\n"
        out += "\nconsole.log(response.status);\nconsole.log(await response.text());\n"
        out += "})();\n"
        return out
    }

    private static func jsValue(_ field: ExportField, redact: Bool) -> String {
        if !field.isSecret { return jsString(field.prefix) }
        if !redact { return jsString(field.realValue) }
        let env = "process.env.\(field.envVar)"
        if field.prefix.isEmpty { return env }
        return "\(jsString(field.prefix)) + \(env)"
    }

    private static func jsBody(_ body: ExportBody, redact: Bool) -> String? {
        switch body {
        case .none:
            return nil
        case .raw(let text, _):
            return jsString(text)
        case .urlEncoded(let pairs):
            let entries = pairs.map { "\(jsString($0.key)): \(jsString($0.value))" }
            return "new URLSearchParams({ " + entries.joined(separator: ", ") + " })"
        case .form(let fields):
            var out = "(() => { const fd = new FormData();\n"
            for field in fields {
                out += "  fd.append(\(jsString(field.name)), \(jsString(field.value)));\n"
            }
            out += "  return fd; })()"
            return out
        case .binary(let path):
            return "fs.readFileSync(\(jsString(path)))"
        }
    }

    // MARK: - Escaping helpers

    /// POSIX single-quote body: everything is literal between the quotes, the one
    /// exception being the quote itself, emitted as `'\''`.
    static func shellEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "'", with: "'\\''")
    }

    private static func pyString(_ value: String) -> String {
        var out = value
        out = out.replacingOccurrences(of: "\\", with: "\\\\")
        out = out.replacingOccurrences(of: "\"", with: "\\\"")
        out = out.replacingOccurrences(of: "\n", with: "\\n")
        out = out.replacingOccurrences(of: "\r", with: "\\r")
        out = out.replacingOccurrences(of: "\t", with: "\\t")
        return "\"" + out + "\""
    }

    private static func jsString(_ value: String) -> String {
        var out = value
        out = out.replacingOccurrences(of: "\\", with: "\\\\")
        out = out.replacingOccurrences(of: "\"", with: "\\\"")
        out = out.replacingOccurrences(of: "\n", with: "\\n")
        out = out.replacingOccurrences(of: "\r", with: "\\r")
        out = out.replacingOccurrences(of: "\t", with: "\\t")
        return "\"" + out + "\""
    }
}
