//
//  Snippet.swift
//  jj-type
//
//  Model for the Alfred/Raycast-style 快捷片段 feature: a named block of text
//  behind a short keyword, plus the insert-time variable expansion.
//
//  Expansion is deliberately a PURE function (`SnippetTemplate.expand(_:context:)`)
//  taking a fully materialised context — clock, timezone, clipboard string, uuid —
//  so it can be unit-tested without touching the pasteboard, the date or AppKit.
//  The only MainActor-flavoured helper is `Snippet.expandedContent`, which reads
//  the real pasteboard (NSPasteboard must be read on the main queue).
//
//  Supported variables (unknown ones are left EXACTLY as typed — blanking a
//  variable the user wrote would silently eat their content):
//    {{date}}                  → yyyy-MM-dd
//    {{date:yyyy年MM月dd日}}    → any Unicode DateFormatter pattern
//    {{time}}                  → HH:mm:ss
//    {{time:HH:mm}}            → any pattern
//    {{clipboard}}             → current pasteboard string (empty when none)
//    {{uuid}}                  → one uppercase UUID per insertion
//  `{{cursor}}` is intentionally NOT supported: leaving the caret inside the
//  pasted text needs an Accessibility write path (AXSelectedTextRange on the
//  focused element of another process), which this module does not own. The
//  token therefore stays literal rather than pretending to work.
//

import AppKit

struct Snippet: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    /// The short trigger string typed in the panel (e.g. `mailsig`).
    var keyword: String
    /// Multi-line body; may contain `{{…}}` variables.
    var content: String
    var createdAt: Date?
    var updatedAt: Date?
    /// Manual order inside the library (the settings page reorders it). Never
    /// trusted at read time — the panel sorts by last use — but persisted so a
    /// user-arranged order survives a relaunch.
    var sortIndex: Int

    init(id: UUID = UUID(),
         name: String,
         keyword: String,
         content: String,
         createdAt: Date? = nil,
         updatedAt: Date? = nil,
         sortIndex: Int = 0) {
        self.id = id
        self.name = name
        self.keyword = keyword
        self.content = content
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sortIndex = sortIndex
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, keyword, content, createdAt, updatedAt, sortIndex
    }

    /// Hand-written decode: every key goes through `decodeIfPresent`. A synthesized
    /// decoder treats each field as REQUIRED, so one record written before a field
    /// existed would fail the whole array decode and silently wipe the user's list
    /// (a bug this project already shipped once in NetWatchConfig).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        keyword = try container.decodeIfPresent(String.self, forKey: .keyword) ?? ""
        content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        sortIndex = try container.decodeIfPresent(Int.self, forKey: .sortIndex) ?? 0
    }
}

extension Snippet {
    /// Keyword in its canonical compare form (the panel matches case-insensitively,
    /// so the stored value is normalised once at save time).
    var normalizedKeyword: String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var displayTitle: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? keyword : name
    }

    /// Single-line preview for a result row: first non-blank line, newlines folded,
    /// hard-capped so a 20 KB body cannot widen the panel.
    var oneLinePreview: String {
        let folded = content
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        let capped = folded.count > 120 ? String(folded.prefix(120)) + "…" : folded
        return capped.replacingOccurrences(of: "\t", with: " ")
    }

    /// The line count, for the "· 3 行" hint on multi-line bodies.
    var lineCount: Int {
        max(1, content.components(separatedBy: "\n").count)
    }

    /// Content with every variable resolved RIGHT NOW. MainActor by default — the
    /// pasteboard read must stay on the main queue.
    var expandedContent: String {
        SnippetTemplate.expand(content, context: SnippetExpansionContext.current())
    }
}

/// Everything the expansion needs, materialised by the caller so the resolver
/// itself never reads a clock, a locale or the pasteboard.
nonisolated struct SnippetExpansionContext: Sendable {
    var now: Date
    var clipboardText: String?
    var uuid: String
    var calendar: Calendar
    var timeZone: TimeZone
    var locale: Locale

    init(now: Date = Date(),
         clipboardText: String? = nil,
         uuid: String = UUID().uuidString,
         calendar: Calendar = Calendar(identifier: .gregorian),
         timeZone: TimeZone = .current,
         locale: Locale = .current) {
        self.now = now
        self.clipboardText = clipboardText
        self.uuid = uuid
        self.calendar = calendar
        self.timeZone = timeZone
        self.locale = locale
    }

    /// Real-world context: the current clock plus the current pasteboard string.
    /// NSPasteboard is main-queue-affine, so callers must be on the main actor —
    /// which `Snippet.expandedContent` (MainActor by default) guarantees.
    static func current() -> SnippetExpansionContext {
        SnippetExpansionContext(clipboardText: NSPasteboard.general.string(forType: .string))
    }
}

nonisolated enum SnippetTemplate {
    /// `{{date}}` / `{{time}}` fallback patterns (the Raycast/Alfred defaults).
    static let defaultDatePattern = "yyyy-MM-dd"
    static let defaultTimePattern = "HH:mm:ss"

    /// Replace every recognised `{{…}}` token. Unknown tokens — and unbalanced
    /// braces — are copied through verbatim, never dropped.
    static func expand(_ text: String, context: SnippetExpansionContext) -> String {
        guard text.contains("{{") else { return text }
        var result = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{") {
            result.append(contentsOf: rest[rest.startIndex..<open.lowerBound])
            let afterOpen = rest[open.upperBound...]
            guard let close = afterOpen.range(of: "}}") else {
                // Unterminated: the "{{" is prose (e.g. code samples), keep it.
                result.append("{{")
                result.append(contentsOf: afterOpen)
                return result
            }
            let inner = String(afterOpen[..<close.lowerBound])
            rest = afterOpen[close.upperBound...]
            if let value = value(for: inner, context: context) {
                result.append(value)
            } else {
                result.append("{{")
                result.append(inner)
                result.append("}}")
            }
        }
        result.append(contentsOf: rest)
        return result
    }

    /// nil = not a variable we know → the caller re-emits the literal token.
    private static func value(for rawInner: String, context: SnippetExpansionContext) -> String? {
        let inner = rawInner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty else { return nil }
        let name: String
        let parameter: String
        if let colon = inner.firstIndex(of: ":") {
            name = String(inner[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            parameter = String(inner[inner.index(after: colon)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            name = inner
            parameter = ""
        }
        switch name.lowercased() {
        case "date":
            return format(parameter.isEmpty ? defaultDatePattern : parameter, context: context)
        case "time":
            return format(parameter.isEmpty ? defaultTimePattern : parameter, context: context)
        case "clipboard":
            return context.clipboardText ?? ""
        case "uuid":
            return context.uuid
        default:
            return nil
        }
    }

    /// One formatter per call on purpose: a shared cache would be mutable global
    /// state reachable off the main actor. An insertion formats at most a couple
    /// of tokens, which is far below any measurable cost.
    private static func format(_ pattern: String, context: SnippetExpansionContext) -> String {
        let formatter = DateFormatter()
        formatter.locale = context.locale
        formatter.calendar = context.calendar
        formatter.timeZone = context.timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: context.now)
    }
}

/// Seeded examples. Fixed ids (same discipline as `QuickAction.fixedId`) so the
/// library can tell an example from a user snippet. Unlike the AI quick actions,
/// a deleted example is NEVER re-added: dropping it is a deliberate choice.
enum SnippetCatalog {
    /// The last group must be EXACTLY 12 digits — a 13-digit tail makes
    /// `UUID(uuidString:)` return nil (see QuickAction.swift).
    static func fixedId(_ index: Int) -> UUID {
        let suffix = String(format: "%012d", index)
        return UUID(uuidString: "00000000-0000-0001-0000-\(suffix)") ?? UUID()
    }

    static let builtInExamples: [Snippet] = [
        Snippet(
            id: fixedId(1),
            name: "邮箱签名",
            keyword: "mailsig",
            content: "Best regards,\nJJType"
        ),
        Snippet(
            id: fixedId(2),
            name: "今日日期",
            keyword: "date",
            content: "{{date}}"
        ),
        Snippet(
            id: fixedId(3),
            name: "当前时间",
            keyword: "time",
            content: "{{time}}"
        ),
        Snippet(
            id: fixedId(4),
            name: "唯一编号",
            keyword: "uuid",
            content: "{{uuid}}"
        ),
    ]

    static var builtInIds: Set<UUID> {
        Set(builtInExamples.map(\.id))
    }

    static func isBuiltIn(_ id: UUID) -> Bool {
        builtInIds.contains(id)
    }
}
