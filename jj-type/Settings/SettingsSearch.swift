//
//  SettingsSearch.swift
//  jj-type
//
//  Pure search core for the settings window. The caller hands over a catalog
//  built from data it already has (page title/subtitle + section headers, form
//  labels, hints, checkbox titles) and gets ranked, de-duplicated rows back that
//  it can render directly and use to jump to a page.
//
//  Matching follows the launcher's rules instead of inventing new ones:
//  case-insensitive substring PLUS full pinyin PLUS per-syllable initials (the
//  same two-step `CFStringTransform` recipe as `AppIndex.pinyinAliases`), and
//  every whitespace-separated query token must land somewhere. Transliteration
//  runs once at index-build time, never per keystroke.
//
//  Everything here is `nonisolated` and value-typed: no AppKit, no main actor,
//  no side effects — so it is unit-testable on its own.
//

import Foundation

// MARK: - Pinyin

/// Latin forms of one piece of text: "北京" → spaced "bei jing", compact
/// "beijing", initials "bj". Empty for pure-ASCII text, whose raw form already
/// matches directly — so the transform never runs where it cannot help.
nonisolated struct JJTPinyinForms: Sendable, Equatable {
    let spaced: String
    let compact: String
    let initials: String

    static let none = JJTPinyinForms(spaced: "", compact: "", initials: "")
    var isEmpty: Bool { spaced.isEmpty }

    static func of(_ text: String) -> JJTPinyinForms {
        guard text.unicodeScalars.contains(where: { $0.value > 0x7F }) else { return .none }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable as CFMutableString, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable as CFMutableString, nil, kCFStringTransformStripDiacritics, false)
        let syllables = (mutable as String)
            .lowercased()
            .split(separator: " ")
            .map(String.init)
        guard !syllables.isEmpty else { return .none }
        return JJTPinyinForms(
            spaced: syllables.joined(separator: " "),
            compact: syllables.joined(),
            initials: syllables.compactMap(\.first).map(String.init).joined()
        )
    }
}

// MARK: - Catalog value types

/// What kind of text a catalog entry describes. The weight is the ranking bonus:
/// a section header is a better answer than one clause inside a paragraph of
/// hint text, even when both contain the query.
nonisolated enum SettingsSearchFieldKind: String, Sendable, CaseIterable {
    case pageTitle
    case pageSubtitle
    case sectionHeader
    case checkboxTitle
    case formLabel
    case caption
    case hint

    var weight: Int {
        switch self {
        case .pageTitle: return 30
        case .pageSubtitle: return 10
        case .sectionHeader: return 22
        case .checkboxTitle: return 20
        case .formLabel: return 18
        case .caption: return 12
        case .hint: return 6
        }
    }

    /// Short Chinese chip label for a result row.
    var badge: String {
        switch self {
        case .pageTitle: return "设置页"
        case .pageSubtitle: return "说明"
        case .sectionHeader: return "分组"
        case .checkboxTitle: return "开关"
        case .formLabel: return "选项"
        case .caption: return "按钮"
        case .hint: return "说明文字"
        }
    }
}

/// One searchable piece of text inside a page.
nonisolated struct SettingsSearchField: Sendable, Equatable {
    let kind: SettingsSearchFieldKind
    let text: String

    init(kind: SettingsSearchFieldKind, text: String) {
        self.kind = kind
        self.text = text
    }
}

/// One page of the settings window: its identity plus everything it contains.
nonisolated struct SettingsSearchEntry: Sendable {
    /// Index into the window's `specs` / `pages` arrays — the jump target.
    let pageIndex: Int
    let title: String
    let subtitle: String
    let fields: [SettingsSearchField]

    init(pageIndex: Int, title: String, subtitle: String = "", fields: [SettingsSearchField] = []) {
        self.pageIndex = pageIndex
        self.title = title
        self.subtitle = subtitle
        self.fields = fields
    }
}

/// One renderable hit. `pageIndex` is the navigation target, `matchedText` the
/// row's headline (which control actually matched, not just the page).
nonisolated struct SettingsSearchResult: Sendable, Equatable {
    let pageIndex: Int
    let pageTitle: String
    let pageSubtitle: String
    let matchedText: String
    let matchedKind: SettingsSearchFieldKind
    let score: Int
    /// The page title itself matched: the row reads as "前往 某页".
    let isPageHit: Bool

    /// Truncated single-line preview for a secondary row line.
    var snippet: String { SettingsSearchResult.preview(matchedText) }

    static func preview(_ text: String, limit: Int = 90) -> String {
        let oneLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        if oneLine.count <= limit { return oneLine }
        return String(oneLine.prefix(limit)) + "…"
    }
}

// MARK: - Index

nonisolated struct SettingsSearchIndex: Sendable {
    private struct PreparedField {
        let kind: SettingsSearchFieldKind
        let text: String
        let lower: String
        let pinyin: JJTPinyinForms
    }

    private struct PreparedEntry {
        let pageIndex: Int
        let title: String
        let subtitle: String
        let fields: [PreparedField]
    }

    private let prepared: [PreparedEntry]

    static let empty = SettingsSearchIndex([])

    /// Field-length ceiling for harvested prose: hint paragraphs are long, and a
    /// 4 KB blob adds nothing to a search row.
    static let maximumFieldLength = 600

    init(_ entries: [SettingsSearchEntry]) {
        prepared = entries.map { entry in
            // The page title/subtitle are searchable even when the caller only
            // passes them as identity, so they are synthesized into fields.
            var fields: [PreparedField] = [
                Self.prepare(SettingsSearchField(kind: .pageTitle, text: entry.title)),
                Self.prepare(SettingsSearchField(kind: .pageSubtitle, text: entry.subtitle)),
            ]
            for field in entry.fields {
                let preparedField = Self.prepare(field)
                guard !preparedField.lower.isEmpty else { continue }
                fields.append(preparedField)
            }
            return PreparedEntry(pageIndex: entry.pageIndex,
                                 title: entry.title,
                                 subtitle: entry.subtitle,
                                 fields: fields)
        }
    }

    private static func prepare(_ field: SettingsSearchField) -> PreparedField {
        let raw = field.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = raw.count > maximumFieldLength ? String(raw.prefix(maximumFieldLength)) : raw
        return PreparedField(kind: field.kind,
                             text: clipped,
                             lower: clipped.lowercased(),
                             pinyin: JJTPinyinForms.of(clipped))
    }

    /// Whitespace-separated, lower-cased query tokens (empty runs dropped).
    static func tokens(for query: String) -> [String] {
        query.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    /// Ranked hits. One row per (page, control): a page that answers the query
    /// through several controls contributes at most `maxPerEntry` rows, so twelve
    /// matches from one page cannot bury the other twelve pages.
    func search(_ query: String, limit: Int = 12, maxPerEntry: Int = 3) -> [SettingsSearchResult] {
        let tokens = Self.tokens(for: query)
        guard !tokens.isEmpty, limit > 0, maxPerEntry > 0 else { return [] }

        var collected: [SettingsSearchResult] = []
        for entry in prepared {
            guard let hits = Self.evaluate(entry, tokens: tokens) else { continue }
            collected.append(contentsOf: hits.prefix(maxPerEntry))
        }

        // Score first, then catalog order, then text: equal-scoring rows keep the
        // sidebar order the user already knows.
        collected.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.pageIndex != rhs.pageIndex { return lhs.pageIndex < rhs.pageIndex }
            return lhs.matchedText < rhs.matchedText
        }

        var seen = Set<String>()
        var unique: [SettingsSearchResult] = []
        for result in collected {
            guard !seen.contains("\(result.pageIndex)\u{1}\(result.matchedText.lowercased())") else { continue }
            seen.insert("\(result.pageIndex)\u{1}\(result.matchedText.lowercased())")
            unique.append(result)
            if unique.count >= limit { break }
        }
        return unique
    }

    /// All tokens must hit at least one field of the entry; each field that
    /// answers at least one token then becomes its own candidate row.
    private static func evaluate(_ entry: PreparedEntry, tokens: [String]) -> [SettingsSearchResult]? {
        var bestPerField: [Int: Int] = [:]
        var titleMatched = false

        for token in tokens {
            var tokenBest = 0
            var tokenField: Int?
            for (index, field) in entry.fields.enumerated() {
                guard let base = baseScore(token, field) else { continue }
                let weighted = base + field.kind.weight
                if weighted > tokenBest {
                    tokenBest = weighted
                    tokenField = index
                }
                if let previous = bestPerField[index], previous >= weighted { continue }
                bestPerField[index] = weighted
            }
            guard let winner = tokenField, tokenBest > 0 else { return nil }
            if entry.fields[winner].kind == .pageTitle { titleMatched = true }
        }

        guard !bestPerField.isEmpty else { return nil }
        // A page reached by its own name is the row the user most likely wants.
        let pageBonus = titleMatched ? 24 : 0

        let results = bestPerField.compactMap { index, score -> SettingsSearchResult? in
            guard index < entry.fields.count else { return nil }
            let field = entry.fields[index]
            guard !field.text.isEmpty else { return nil }
            return SettingsSearchResult(pageIndex: entry.pageIndex,
                                        pageTitle: entry.title,
                                        pageSubtitle: entry.subtitle,
                                        matchedText: field.text,
                                        matchedKind: field.kind,
                                        score: score + pageBonus,
                                        isPageHit: field.kind == .pageTitle)
        }
        return results.isEmpty ? nil : results.sorted { $0.score > $1.score }
    }

    /// Base relevance of one token against one field, nil when it does not hit.
    /// Raw text wins over pinyin, which wins over initials.
    private static func baseScore(_ token: String, _ field: PreparedField) -> Int? {
        guard !field.lower.isEmpty, !token.isEmpty else { return nil }
        if field.lower == token { return 100 }
        if field.lower.hasPrefix(token) { return 84 }
        if field.lower.contains(token) { return 62 }

        let pinyin = field.pinyin
        if !pinyin.isEmpty {
            if pinyin.compact == token { return 58 }
            if pinyin.compact.hasPrefix(token) { return 48 }
            // "服务" matches the token "wu" through its own syllable only.
            if pinyin.spaced.split(separator: " ").contains(where: { $0.hasPrefix(token) }) { return 44 }
            if pinyin.compact.contains(token) { return 32 }
            if pinyin.initials == token { return 50 }
            // Initials are a letter soup: short tokens must match from the front,
            // otherwise one letter would match every page in the window.
            if token.count >= 2, pinyin.initials.hasPrefix(token) { return 40 }
            if token.count >= 3, pinyin.initials.contains(token) { return 24 }
        }
        return nil
    }
}
