//
//  DevToolTransforms.swift
//  jj-type
//
//  Pure string transforms behind the ⌥J developer tool: JSON, Base64, URI,
//  hashes, JWT, timestamps, naming styles and URL parsing.
//
//  Kept free of AppKit so the whole surface can be exercised by a plain
//  `swiftc` harness (the window controller only renders the result). Every
//  function is total: bad input returns an error string, never throws.
//

import CryptoKit
import Foundation

nonisolated enum DevToolTransforms {
    enum Kind: CaseIterable {
        case jsonPretty, jsonMinify, jsonToString, stringToJson
        case base64Encode, base64Decode, uriEncode, uriDecode
        case hashMD5, hashSHA1, hashSHA256
        case timestamp, jwt, naming, url

        var displayName: String {
            switch self {
            case .jsonPretty: return "JSON 格式化"
            case .jsonMinify: return "JSON 压缩"
            case .jsonToString: return "JSON 转字符串"
            case .stringToJson: return "字符串转 JSON"
            case .base64Encode: return "Base64 编码"
            case .base64Decode: return "Base64 解码"
            case .uriEncode: return "URI 编码"
            case .uriDecode: return "URI 解码"
            case .hashMD5: return "MD5"
            case .hashSHA1: return "SHA1"
            case .hashSHA256: return "SHA256"
            case .timestamp: return "时间戳转换"
            case .jwt: return "JWT 解码"
            case .naming: return "命名转换"
            case .url: return "URL 解析"
            }
        }
    }

    struct Result {
        var output: String?
        var error: String?
        /// Parsed JSON object for the tree view (jsonPretty / jwt only).
        var object: Any?
        /// Extra one-line status (JWT expiry, timestamp zone, …).
        var note: String?
    }

    // MARK: - Entry point

    static func apply(_ kind: Kind, to input: String) -> Result {
        switch kind {
        case .jsonPretty, .jsonMinify, .jsonToString, .stringToJson,
             .base64Encode, .base64Decode, .uriEncode, .uriDecode:
            return applyLegacy(kind, to: input)
        case .hashMD5:
            return Result(output: hash(input, algorithm: .md5), note: "MD5 · 32 位十六进制")
        case .hashSHA1:
            return Result(output: hash(input, algorithm: .sha1), note: "SHA1 · 40 位十六进制")
        case .hashSHA256:
            return Result(output: hash(input, algorithm: .sha256), note: "SHA256 · 64 位十六进制")
        case .timestamp:
            return convertTimestamp(input)
        case .jwt:
            return decodeJWT(input)
        case .naming:
            return convertNaming(input)
        case .url:
            return parseURL(input)
        }
    }

    // MARK: - JSON / Base64 / URI (moved from the window controller)

    private static func applyLegacy(_ kind: Kind, to input: String) -> Result {
        switch kind {
        case .jsonPretty, .jsonMinify:
            guard let data = input.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data,
                                                                  options: [.fragmentsAllowed]) else {
                return Result(error: "不是有效的 JSON")
            }
            let options: JSONSerialization.WritingOptions =
                kind == .jsonPretty ? [.prettyPrinted, .fragmentsAllowed]
                                    : [.fragmentsAllowed]
            guard let output = try? JSONSerialization.data(withJSONObject: object,
                                                           options: options),
                  let text = String(data: output, encoding: .utf8) else {
                return Result(error: "序列化失败")
            }
            return Result(output: text, object: kind == .jsonPretty ? object : nil)
        case .jsonToString:
            // Minified JSON escaped into ONE JSON string literal (with the
            // surrounding quotes) — ready to paste into a code constant.
            guard let data = input.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data,
                                                                  options: [.fragmentsAllowed]) else {
                return Result(error: "不是有效的 JSON")
            }
            guard let compact = try? JSONSerialization.data(withJSONObject: object,
                                                             options: [.fragmentsAllowed]),
                  let compactText = String(data: compact, encoding: .utf8),
                  let literal = try? JSONSerialization.data(withJSONObject: compactText,
                                                             options: [.fragmentsAllowed]),
                  let text = String(data: literal, encoding: .utf8) else {
                return Result(error: "转义失败")
            }
            return Result(output: text)
        case .stringToJson:
            // Accepts a full JSON string literal ("{\"a\":1}") or the escaped
            // body without the surrounding quotes; both unescape to the raw
            // JSON text. Raw line breaks / tabs are normalized so text copied
            // straight out of a code editor parses.
            let body = input.count >= 2 && input.hasPrefix("\"") && input.hasSuffix("\"")
                ? String(input.dropFirst().dropLast())
                : input
            let normalized = body
                .replacingOccurrences(of: "\r\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\t", with: "\\t")
            guard let data = ("\"\(normalized)\"").data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data,
                                                                  options: [.fragmentsAllowed]),
                  let text = object as? String else {
                return Result(error: "不是有效的 JSON 字符串文本")
            }
            return Result(output: text)
        case .base64Encode:
            guard let data = input.data(using: .utf8) else {
                return Result(error: "编码失败")
            }
            return Result(output: data.base64EncodedString())
        case .base64Decode:
            // Line-wrapped base64 (PEM, JWT chunks, email) is common —
            // tolerate whitespace only; any other stray character stays a
            // hard error instead of silently decoding garbage.
            let compact = input.filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: compact),
                  let text = String(data: data, encoding: .utf8) else {
                return Result(error: "不是有效的 Base64 文本")
            }
            return Result(output: text)
        case .uriEncode:
            // JS encodeURIComponent semantics: everything except unreserved
            // marks A-Za-z0-9 - _ . ! ~ * ' ( ) is percent-encoded.
            let allowed = CharacterSet(charactersIn:
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
            guard let encoded = input.addingPercentEncoding(withAllowedCharacters: allowed) else {
                return Result(error: "编码失败")
            }
            return Result(output: encoded)
        case .uriDecode:
            guard let decoded = input.removingPercentEncoding else {
                return Result(error: "不是有效的百分号编码文本")
            }
            return Result(output: decoded)
        default:
            return Result(error: "不支持的操作")
        }
    }

    // MARK: - Hashes

    enum HashAlgorithm {
        case md5, sha1, sha256
    }

    static func hash(_ input: String, algorithm: HashAlgorithm) -> String {
        let data = Data(input.utf8)
        let digest: [UInt8]
        switch algorithm {
        case .md5:
            digest = Array(Insecure.MD5.hash(data: data))
        case .sha1:
            digest = Array(Insecure.SHA1.hash(data: data))
        case .sha256:
            digest = Array(SHA256.hash(data: data))
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - JWT

    static func decodeJWT(_ input: String) -> Result {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else {
            return Result(error: "不是有效的 JWT（应为 header.payload.signature）")
        }
        guard let headerData = base64URLDecode(String(segments[0])),
              let payloadData = base64URLDecode(String(segments[1])),
              let header = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any],
              let payload = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any] else {
            return Result(error: "JWT 的 header / payload 不是有效的 Base64URL JSON")
        }
        let combined: [String: Any] = ["header": header, "payload": payload]
        guard let data = try? JSONSerialization.data(withJSONObject: combined,
                                                      options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return Result(error: "JWT 序列化失败")
        }
        return Result(output: text, object: combined, note: jwtNote(payload: payload))
    }

    private static func base64URLDecode(_ segment: String) -> Data? {
        var text = segment
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = text.count % 4
        if remainder > 0 {
            text += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: text)
    }

    private static func jwtNote(payload: [String: Any]) -> String? {
        var parts: [String] = []
        if let exp = numberValue(payload["exp"]) {
            let date = Date(timeIntervalSince1970: exp)
            let expired = date < Date()
            parts.append("过期时间 \(localString(date))（\(expired ? "已过期" : "有效")）")
        }
        if let iat = numberValue(payload["iat"]) {
            parts.append("签发 \(localString(Date(timeIntervalSince1970: iat)))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func numberValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        return nil
    }

    // MARK: - Timestamp

    static func convertTimestamp(_ input: String) -> Result {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Result(error: "请先输入时间戳或日期") }

        // Epoch: 10 digits = seconds, 13 digits = milliseconds (also accept
        // 11/12/14+ by magnitude so a stray digit never silently misreads).
        if trimmed.allSatisfy(\.isNumber), trimmed.count >= 9 {
            guard let raw = Double(trimmed) else { return Result(error: "时间戳超出范围") }
            let seconds = trimmed.count >= 12 ? raw / 1000 : raw
            let date = Date(timeIntervalSince1970: seconds)
            guard date.timeIntervalSince1970.isFinite else {
                return Result(error: "时间戳超出范围")
            }
            let output = """
            本地：\(localString(date))
            UTC：\(utcString(date))
            ISO8601：\(isoString(date))
            相对：\(relativeString(date))
            """
            return Result(output: output, note: "时间戳 → 日期")
        }

        guard let date = parseDate(trimmed) else {
            return Result(error: "无法识别：请输入 10/13 位时间戳，或 yyyy-MM-dd HH:mm:ss")
        }
        let seconds = Int64(date.timeIntervalSince1970.rounded())
        let milliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let output = """
        秒：\(seconds)
        毫秒：\(milliseconds)
        ISO8601：\(isoString(date))
        """
        return Result(output: output, note: "日期 → 时间戳")
    }

    private static func parseDate(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) { return date }

        let formats = ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
                       "yyyy/MM/dd HH:mm:ss", "yyyy/MM/dd"]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    private static func localString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func utcString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func relativeString(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    // MARK: - Naming styles

    static func convertNaming(_ input: String) -> Result {
        let words = splitWords(input)
        guard !words.isEmpty else {
            return Result(error: "请先输入一个标识符，例如 user_profile")
        }
        let camel = words[0] + words.dropFirst().map(\.capitalized).joined()
        let pascal = words.map(\.capitalized).joined()
        let snake = words.joined(separator: "_")
        let kebab = words.joined(separator: "-")
        let constant = words.map { $0.uppercased() }.joined(separator: "_")
        let title = words.map(\.capitalized).joined(separator: " ")
        let output = """
        camelCase：\(camel)
        PascalCase：\(pascal)
        snake_case：\(snake)
        kebab-case：\(kebab)
        CONSTANT_CASE：\(constant)
        Title Case：\(title)
        """
        return Result(output: output, note: "命名风格转换")
    }

    /// Splits on non-alphanumerics AND camel-case boundaries, so
    /// "HTTPServer_v2" → ["http", "server", "v2"].
    static func splitWords(_ input: String) -> [String] {
        let characters = Array(input)
        var words: [String] = []
        var current = ""
        for (index, character) in characters.enumerated() {
            guard character.isLetter || character.isNumber else {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                continue
            }
            if character.isUppercase, !current.isEmpty {
                let previous = index > 0 ? characters[index - 1] : nil
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                let previousIsLowerOrDigit = previous?.isLowercase == true || previous?.isNumber == true
                let acronymEnds = previous?.isUppercase == true && next?.isLowercase == true
                if previousIsLowerOrDigit || acronymEnds {
                    words.append(current)
                    current = ""
                }
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.lowercased() }
    }

    // MARK: - URL

    static func parseURL(_ input: String) -> Result {
        var candidate = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return Result(error: "请先输入一个网址") }
        if !candidate.contains("://") {
            candidate = "https://" + candidate
        }
        guard let components = URLComponents(string: candidate),
              let host = components.host, !host.isEmpty else {
            return Result(error: "不是有效的网址")
        }
        var lines: [String] = []
        lines.append("scheme：\(components.scheme ?? "")")
        lines.append("host：\(host)")
        if let port = components.port { lines.append("port：\(port)") }
        if let user = components.user, !user.isEmpty { lines.append("user：\(user)") }
        lines.append("path：\(components.path.isEmpty ? "/" : components.path)")
        let queryItems = components.queryItems ?? []
        if queryItems.isEmpty {
            lines.append("query：（无）")
        } else {
            lines.append("query：")
            for item in queryItems {
                lines.append("  \(item.name) = \(item.value ?? "")")
            }
        }
        if let fragment = components.fragment, !fragment.isEmpty {
            lines.append("fragment：\(fragment)")
        }
        return Result(output: lines.joined(separator: "\n"), note: "URL 解析")
    }
}
