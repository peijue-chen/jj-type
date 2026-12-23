//
//  DevToolTextTransforms.swift
//  jj-type
//
//  Pure string helpers behind the 开发工具 → 文本 panel: case conversion,
//  naming-style conversion, whitespace cleanup, text statistics and a small
//  regex tester. Kept free of AppKit so the logic stays testable on its own.
//

import Foundation

nonisolated enum DevToolTextTransforms {
    enum CaseStyle: CaseIterable, Sendable {
        case upper
        case lower
        case title
        case sentence

        var title: String {
            switch self {
            case .upper: return "大写"
            case .lower: return "小写"
            case .title: return "单词首字母"
            case .sentence: return "句首大写"
            }
        }
    }

    enum NamingStyle: CaseIterable, Sendable {
        case camel
        case pascal
        case snake
        case kebab
        case constant

        var title: String {
            switch self {
            case .camel: return "camelCase"
            case .pascal: return "PascalCase"
            case .snake: return "snake_case"
            case .kebab: return "kebab-case"
            case .constant: return "CONSTANT"
            }
        }
    }

    enum WhitespaceMode: CaseIterable, Sendable {
        case trimLines
        case collapseSpaces
        case removeBlankLines
        case removeAllWhitespace

        var title: String {
            switch self {
            case .trimLines: return "去首尾空白"
            case .collapseSpaces: return "合并空格"
            case .removeBlankLines: return "删除空行"
            case .removeAllWhitespace: return "删除所有空白"
            }
        }
    }

    struct TextStatistics: Sendable {
        var characters: Int
        var charactersWithoutWhitespace: Int
        var words: Int
        var lines: Int
        var nonEmptyLines: Int
        var bytes: Int
        var cjkCharacters: Int
    }

    // MARK: - Case

    static func applyCase(_ text: String, style: CaseStyle) -> String {
        switch style {
        case .upper:
            return text.uppercased()
        case .lower:
            return text.lowercased()
        case .title:
            return text.capitalized
        case .sentence:
            var result = ""
            var capitalizeNext = true
            for character in text {
                if capitalizeNext && character.isLetter {
                    result.append(contentsOf: character.uppercased())
                    capitalizeNext = false
                } else {
                    result.append(character)
                    if character == "." || character == "!" || character == "?"
                        || character == "。" || character == "！" || character == "？"
                        || character == "\n" {
                        capitalizeNext = true
                    }
                }
            }
            return result
        }
    }

    // MARK: - Naming

    /// Splits arbitrary identifiers / phrases into words: non-alphanumeric
    /// separators plus camelCase / acronym boundaries (XMLHttpRequest →
    /// XML, Http, Request). CJK text is kept together as one word.
    static func words(in text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        let alphanumerics = CharacterSet.alphanumerics
        let uppercase = CharacterSet.uppercaseLetters
        let lowercase = CharacterSet.lowercaseLetters
        let digits = CharacterSet.decimalDigits

        var tokens: [String] = []
        var current = String.UnicodeScalarView()

        func flush() {
            guard !current.isEmpty else { return }
            tokens.append(String(current))
            current = String.UnicodeScalarView()
        }

        for index in scalars.indices {
            let scalar = scalars[index]
            guard alphanumerics.contains(scalar) else {
                flush()
                continue
            }
            if uppercase.contains(scalar), !current.isEmpty {
                let previous = scalars[index - 1]
                let previousIsLowerOrDigit = lowercase.contains(previous) || digits.contains(previous)
                let nextIsLower = index + 1 < scalars.count
                    && lowercase.contains(scalars[index + 1])
                let currentHasUpper = current.contains { uppercase.contains($0) }
                if previousIsLowerOrDigit || (nextIsLower && currentHasUpper) {
                    flush()
                }
            }
            current.append(scalar)
        }
        flush()
        return tokens
    }

    static func applyNaming(_ text: String, style: NamingStyle) -> String {
        let tokens = words(in: text)
        guard !tokens.isEmpty else { return "" }
        switch style {
        case .camel:
            let first = tokens[0].lowercased()
            let rest = tokens.dropFirst().map { $0.lowercased().capitalized }
            return first + rest.joined()
        case .pascal:
            return tokens.map { $0.lowercased().capitalized }.joined()
        case .snake:
            return tokens.map { $0.lowercased() }.joined(separator: "_")
        case .kebab:
            return tokens.map { $0.lowercased() }.joined(separator: "-")
        case .constant:
            return tokens.map { $0.uppercased() }.joined(separator: "_")
        }
    }

    // MARK: - Whitespace

    static func applyWhitespace(_ text: String, mode: WhitespaceMode) -> String {
        switch mode {
        case .trimLines:
            return text.components(separatedBy: "\n").map { line in
                var trimmed = line
                while let first = trimmed.first, first == " " || first == "\t" {
                    trimmed.removeFirst()
                }
                while let last = trimmed.last, last == " " || last == "\t" {
                    trimmed.removeLast()
                }
                return trimmed
            }.joined(separator: "\n")
        case .collapseSpaces:
            return text.components(separatedBy: "\n").map { line in
                line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                    .joined(separator: " ")
            }.joined(separator: "\n")
        case .removeBlankLines:
            return text.components(separatedBy: "\n").filter { line in
                !line.trimmingCharacters(in: .whitespaces).isEmpty
            }.joined(separator: "\n")
        case .removeAllWhitespace:
            return String(text.filter { !$0.isWhitespace })
        }
    }

    // MARK: - Statistics

    static func statistics(_ text: String) -> TextStatistics {
        let characters = text.count
        let withoutWhitespace = text.filter { !$0.isWhitespace }.count
        let words = text.split(whereSeparator: { $0.isWhitespace }).count
        let lines: Int
        if text.isEmpty {
            lines = 0
        } else {
            lines = text.components(separatedBy: "\n").count
        }
        let nonEmptyLines = text.components(separatedBy: "\n").filter { line in
            !line.trimmingCharacters(in: .whitespaces).isEmpty
        }.count
        let cjk = text.unicodeScalars.filter { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x20000...0x2A6DF).contains(scalar.value)
        }.count
        return TextStatistics(characters: characters,
                              charactersWithoutWhitespace: withoutWhitespace,
                              words: words,
                              lines: lines,
                              nonEmptyLines: nonEmptyLines,
                              bytes: text.utf8.count,
                              cjkCharacters: cjk)
    }

    static func formatStatistics(_ stats: TextStatistics) -> String {
        [
            "字符数：\(stats.characters)",
            "不含空白：\(stats.charactersWithoutWhitespace)",
            "词数：\(stats.words)",
            "行数：\(stats.lines)",
            "非空行：\(stats.nonEmptyLines)",
            "中文字符：\(stats.cjkCharacters)",
            "字节数（UTF-8）：\(stats.bytes)",
        ].joined(separator: "\n")
    }
}

// MARK: - Regex tester

nonisolated enum DevToolRegex {
    struct Options: Sendable {
        var ignoreCase = false
        var multiline = false
        var dotMatchesNewlines = false
    }

    struct MatchInfo: Sendable {
        var range: NSRange
        var value: String
        var groups: [String?]
    }

    static func regularExpression(pattern: String, options: Options) throws -> NSRegularExpression {
        guard !pattern.isEmpty else {
            throw RegexError.invalid("请输入正则表达式")
        }
        var flags: NSRegularExpression.Options = []
        if options.ignoreCase { flags.insert(.caseInsensitive) }
        if options.multiline { flags.insert(.anchorsMatchLines) }
        if options.dotMatchesNewlines { flags.insert(.dotMatchesLineSeparators) }
        do {
            return try NSRegularExpression(pattern: pattern, options: flags)
        } catch {
            throw RegexError.invalid("正则表达式无效：\(error.localizedDescription)")
        }
    }

    static func matches(pattern: String, in text: String, options: Options) throws -> [MatchInfo] {
        let regex = try regularExpression(pattern: pattern, options: options)
        let nsText = text as NSString
        let results = regex.matches(in: text,
                                    options: [],
                                    range: NSRange(location: 0, length: nsText.length))
        return results.map { result in
            let value = nsText.substring(with: result.range)
            var groups: [String?] = []
            let groupCount = max(0, result.numberOfRanges - 1)
            if groupCount > 0 {
                for group in 1...groupCount {
                    let range = result.range(at: group)
                    if range.location == NSNotFound {
                        groups.append(nil)
                    } else {
                        groups.append(nsText.substring(with: range))
                    }
                }
            }
            return MatchInfo(range: result.range, value: value, groups: groups)
        }
    }

    static func replace(pattern: String, in text: String, template: String,
                        options: Options) throws -> (output: String, count: Int) {
        let regex = try regularExpression(pattern: pattern, options: options)
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let count = regex.numberOfMatches(in: text, options: [], range: fullRange)
        let output = regex.stringByReplacingMatches(in: text,
                                                    options: [],
                                                    range: fullRange,
                                                    withTemplate: template)
        return (output, count)
    }

    static func formatMatches(_ matches: [MatchInfo], pattern: String) -> String {
        guard !matches.isEmpty else { return "未找到匹配" }
        var lines = ["共 \(matches.count) 处匹配（表达式：\(pattern)）", ""]
        for (index, match) in matches.enumerated() {
            let escaped = escapeVisible(match.value)
            lines.append("#\(index + 1)  位置 \(match.range.location) + \(match.range.length)  \"\(escaped)\"")
            for (groupIndex, group) in match.groups.enumerated() {
                if let group {
                    lines.append("    组 \(groupIndex + 1)：\"\(escapeVisible(group))\"")
                } else {
                    lines.append("    组 \(groupIndex + 1)：（未参与匹配）")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func escapeVisible(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    enum RegexError: LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let message): return message
            }
        }
    }
}
