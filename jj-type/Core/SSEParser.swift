//
//  SSEParser.swift
//  jj-type
//
//  Incremental Server-Sent Events parsing for the streaming AI client, plus a
//  partial-JSON field extractor so the UI can show the translation as it is
//  being generated (the model still answers with {"corrected","translation"}).
//
//  Both types are pure Foundation and total: a malformed chunk is ignored, a
//  half-written escape simply ends the preview.
//

import Foundation

/// Splits a byte stream into SSE `data:` payloads. Chunks may end mid-line;
/// the remainder is carried over to the next call.
nonisolated struct SSEParser {
    private var buffer = ""

    /// Feeds one decoded chunk and returns every complete `data:` payload.
    mutating func consume(_ chunk: String) -> [String] {
        buffer += chunk
        var payloads: [String] = []
        // CRLF-SAFE splitting. `String.firstIndex(of: "\n")` is a GRAPHEME
        // search: a CRLF stream keeps "\r\n" as one Character and is never
        // found, so the buffer would grow forever and every CRLF server
        // (most of them) would stream nothing at all. Split on the newline
        // SCALARS via UTF-8 view instead — byte offsets map linearly.
        while let range = buffer.utf8.firstRange(of: [0x0A]) {
            let lineBytes = buffer.utf8[..<range.lowerBound]
            buffer = String(decoding: buffer.utf8[range.upperBound...], as: UTF8.self)
            var line = String(decoding: lineBytes, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            if let payload = Self.payload(from: line) {
                payloads.append(payload)
            }
        }
        return payloads
    }

    /// Flushes a trailing line that never got its newline (server closed).
    mutating func flush() -> [String] {
        guard !buffer.isEmpty else { return [] }
        var line = String(decoding: buffer.utf8, as: UTF8.self)
        buffer = ""
        if line.hasSuffix("\r") { line.removeLast() }
        return Self.payload(from: line).map { [$0] } ?? []
    }

    private static func payload(from line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        var value = String(line.dropFirst(5))
        if value.hasPrefix(" ") { value.removeFirst() }
        return value
    }
}

/// Extracts the (possibly still growing) string value of a JSON key from a
/// partial document. Used for live previews only — the final answer always
/// goes through `PromptBuilder.parse`.
nonisolated enum PartialJSONField {
    static func stringValue(for key: String, in text: String) -> String? {
        guard let keyRange = text.range(of: "\"\(key)\"") else { return nil }
        var index = keyRange.upperBound
        skipWhitespace(in: text, index: &index)
        guard index < text.endIndex, text[index] == ":" else { return nil }
        index = text.index(after: index)
        skipWhitespace(in: text, index: &index)
        guard index < text.endIndex, text[index] == "\"" else { return nil }
        index = text.index(after: index)

        var result = ""
        var escaped = false
        while index < text.endIndex {
            let character = text[index]
            if escaped {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "/": result.append("/")
                case "u":
                    if let (decoded, next) = decodeUnicodeEscape(in: text, after: index) {
                        result.append(decoded)
                        index = next
                        escaped = false
                        continue
                    }
                    // Incomplete \uXXXX at the stream tail: stop the preview.
                    return result.isEmpty ? nil : result
                default:
                    result.append(character)
                }
                escaped = false
                index = text.index(after: index)
                continue
            }
            if character == "\\" {
                escaped = true
                index = text.index(after: index)
                continue
            }
            if character == "\"" {
                return result
            }
            result.append(character)
            index = text.index(after: index)
        }
        // Unterminated string: the model is still writing it.
        return result.isEmpty ? nil : result
    }

    private static func skipWhitespace(in text: String, index: inout String.Index) {
        while index < text.endIndex, text[index].isWhitespace {
            index = text.index(after: index)
        }
    }

    /// Decodes `\uXXXX` (and a following low surrogate) starting at the "u".
    /// Returns the decoded character and the index AFTER the escape.
    private static func decodeUnicodeEscape(in text: String,
                                            after uIndex: String.Index) -> (Character, String.Index)? {
        guard let (high, afterHigh) = hex4(in: text, from: uIndex) else { return nil }
        if (0xD800...0xDBFF).contains(high) {
            // Surrogate pair: expect \uDC00…\uDFFF right after.
            guard afterHigh < text.endIndex, text[afterHigh] == "\\" else { return nil }
            let uIndex2 = text.index(after: afterHigh)
            guard uIndex2 < text.endIndex, text[uIndex2] == "u" else { return nil }
            guard let (low, afterLow) = hex4(in: text, from: uIndex2),
                  (0xDC00...0xDFFF).contains(low) else { return nil }
            let scalarValue = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
            guard let scalar = Unicode.Scalar(scalarValue) else { return nil }
            return (Character(scalar), afterLow)
        }
        guard let scalar = Unicode.Scalar(high) else { return nil }
        return (Character(scalar), afterHigh)
    }

    /// Reads four hex digits after the "u" at `uIndex`.
    private static func hex4(in text: String, from uIndex: String.Index) -> (UInt32, String.Index)? {
        var cursor = text.index(after: uIndex)
        var hex = ""
        for _ in 0..<4 {
            guard cursor < text.endIndex else { return nil }
            hex.append(text[cursor])
            cursor = text.index(after: cursor)
        }
        guard let value = UInt32(hex, radix: 16) else { return nil }
        return (value, cursor)
    }
}
