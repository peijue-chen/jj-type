//
//  SnippetStore.swift
//  jj-type
//
//  The 快捷片段 library: a Codable list in UserDefaults (`jjtype.snippets.list`),
//  small text payloads only, so no App Support JSON files are needed (that pattern
//  belongs to clipboard images). Follows SettingsStore exactly: decode with a
//  hand-written `Snippet.init(from:)`, re-encode on mutation, and NEVER write when
//  nothing changed.
//
//  Seeding rule: the built-in examples are inserted ONLY when the list key has
//  never existed. QuickAction re-inserts a missing built-in on every launch — right
//  for actions the product must always ship, wrong for snippets, where deleting an
//  example is a deliberate choice that a re-seed would undo. A stored (even empty)
//  array therefore means "the user owns this list now".
//
//  Matching mirrors the launcher: every whitespace token must hit somewhere, and a
//  keyword hit outranks a name hit which outranks a content hit. Chinese text also
//  matches by full pinyin spelling and by initials (CFStringTransform, same recipe
//  as AppIndex.pinyinAliases), so 「签名」 is reachable as `qianming` and as `qm`.
//

import Foundation
import CoreGraphics

@MainActor
final class SnippetStore {
    static let shared = SnippetStore()

    enum Key {
        static let list = "jjtype.snippets.list"
        /// Insert counts, newest stats keyed by snippet id (uuidString).
        static let usage = "jjtype.snippet.usage"
        /// Last-insert time per snippet id (timeIntervalSinceReferenceDate).
        static let lastUsed = "jjtype.snippet.lastUsed"
        /// Last panel frame ("x|y|w|h"); the panel restores the ORIGIN and derives
        /// its own width/height, so a stale size can never break the layout.
        static let panelFrame = "jjtype.snippet.panelFrame"
    }

    /// Fired on every add / update / delete / reorder (menu + settings page).
    var onSnippetsChanged: (() -> Void)?

    /// Library order (`sortIndex` ascending).
    private(set) var snippets: [Snippet] = []

    private let defaults: UserDefaults
    private var usageCounts: [String: Int] = [:]
    private var lastUsedTimes: [String: TimeInterval] = [:]
    /// CFStringTransform is not free; names repeat on every keystroke.
    private var pinyinCache: [String: String] = [:]
    private static let pinyinCacheLimit = 300

    /// Set when the persisted blob exists but cannot be decoded. Persisting an
    /// in-memory list in that state would overwrite data we never read, so writes
    /// stay blocked until the next successful load.
    private var persistenceBlocked = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        usageCounts = (defaults.dictionary(forKey: Key.usage) as? [String: Int]) ?? [:]
        lastUsedTimes = (defaults.dictionary(forKey: Key.lastUsed) as? [String: TimeInterval]) ?? [:]
        load()
    }

    // MARK: - Load / persist

    private func load() {
        guard let data = defaults.data(forKey: Key.list) else {
            // Never seeded: first launch in this container.
            snippets = SnippetCatalog.builtInExamples.enumerated().map { offset, example in
                var snippet = example
                snippet.sortIndex = offset
                snippet.createdAt = Date()
                return snippet
            }
            persist()
            return
        }
        guard let decoded = try? JSONDecoder().decode([Snippet].self, from: data) else {
            // Key exists but is unreadable (foreign write, truncated blob). Show an
            // empty library and refuse to persist: writing here would destroy the
            // only copy of the user's snippets.
            snippets = []
            persistenceBlocked = true
            NSLog("[JJType] snippet list unreadable — persistence blocked until it is fixed")
            return
        }
        snippets = decoded.sorted {
            if $0.sortIndex != $1.sortIndex { return $0.sortIndex < $1.sortIndex }
            return $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending
        }
    }

    /// Re-reads every persisted value (used after a settings backup import). Does
    /// NOT re-seed: an existing list is the user's, whatever it contains.
    func reloadFromDefaults() {
        persistenceBlocked = false
        usageCounts = (defaults.dictionary(forKey: Key.usage) as? [String: Int]) ?? [:]
        lastUsedTimes = (defaults.dictionary(forKey: Key.lastUsed) as? [String: TimeInterval]) ?? [:]
        if defaults.data(forKey: Key.list) == nil {
            snippets = []
        } else {
            load()
        }
        onSnippetsChanged?()
    }

    private func persist() {
        guard !persistenceBlocked else { return }
        guard let data = try? JSONEncoder().encode(snippets) else { return }
        defaults.set(data, forKey: Key.list)
    }

    /// Write-only-on-change: `snippets` is the value the blob must reproduce, so an
    /// identical list never hits UserDefaults (SettingsStore's rule).
    private func replace(_ next: [Snippet]) {
        guard next != snippets else { return }
        snippets = next
        persist()
        onSnippetsChanged?()
    }

    // MARK: - CRUD

    func snippet(withId id: UUID) -> Snippet? {
        snippets.first { $0.id == id }
    }

    /// Insert or replace by id — the single entry point the panel editor uses.
    /// Returns the stored record (a new one carries its assigned `sortIndex`).
    @discardableResult
    func save(_ snippet: Snippet) -> Snippet {
        if snippets.contains(where: { $0.id == snippet.id }) {
            update(snippet)
            return self.snippet(withId: snippet.id) ?? snippet
        }
        return add(snippet)
    }

    @discardableResult
    func add(_ snippet: Snippet) -> Snippet {
        var stored = snippet
        stored.sortIndex = (snippets.map(\.sortIndex).max() ?? -1) + 1
        if stored.createdAt == nil { stored.createdAt = Date() }
        var next = snippets
        next.append(stored)
        next.sort {
            if $0.sortIndex != $1.sortIndex { return $0.sortIndex < $1.sortIndex }
            return $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending
        }
        replace(next)
        return stored
    }

    /// Replaces the record with the same id. `createdAt` is never moved backwards
    /// by an edit and `updatedAt` only bumps when user-visible fields change.
    func update(_ snippet: Snippet) {
        guard let index = snippets.firstIndex(where: { $0.id == snippet.id }) else {
            add(snippet)
            return
        }
        var next = snippets
        let existing = snippets[index]
        let bodyChanged = existing.name != snippet.name
            || existing.keyword != snippet.keyword
            || existing.content != snippet.content
        var stored = snippet
        stored.createdAt = existing.createdAt ?? snippet.createdAt
        stored.sortIndex = existing.sortIndex
        stored.updatedAt = bodyChanged ? Date() : (existing.updatedAt ?? snippet.updatedAt)
        guard stored != existing else { return }
        next[index] = stored
        replace(next)
    }

    func delete(id: UUID) {
        guard let index = snippets.firstIndex(where: { $0.id == id }) else { return }
        var next = snippets
        next.remove(at: index)
        renumber(&next)
        replace(next)
        dropStats(for: id)
    }

    /// Reorder within the library view (`from`/`to` are indices of `snippets`).
    func move(from: Int, to: Int) {
        guard from >= 0, from < snippets.count, to >= 0, to < snippets.count, from != to else { return }
        var next = snippets
        let moved = next.remove(at: from)
        next.insert(moved, at: min(to, next.count))
        renumber(&next)
        replace(next)
    }

    /// `sortIndex` is the array position after every structural change, so the
    /// persisted order can never drift from the in-memory one.
    private func renumber(_ list: inout [Snippet]) {
        for index in list.indices where list[index].sortIndex != index {
            list[index].sortIndex = index
        }
    }

    // MARK: - Keyword conflicts

    /// Chinese warning when another snippet answers to the same keyword; nil when
    /// the keyword is free. Duplicate keywords are ALLOWED (the earlier row wins and
    /// the panel tells the user), this only surfaces the consequence.
    func duplicateKeywordWarning(for keyword: String, excluding id: UUID?) -> String? {
        let normalized = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        let clash = snippets.first {
            $0.id != id && $0.normalizedKeyword == normalized
        }
        guard let clash else { return nil }
        return "关键词「\(normalized)」已被「\(clash.displayTitle)」使用，两者都会出现，⏎ 只会插入靠前的一条"
    }

    // MARK: - Usage stats

    func usageCount(for id: UUID) -> Int {
        usageCounts[id.uuidString] ?? 0
    }

    func lastUsedDate(for id: UUID) -> Date? {
        guard let value = lastUsedTimes[id.uuidString] else { return nil }
        return Date(timeIntervalSinceReferenceDate: value)
    }

    /// Called on every successful insertion.
    func recordUse(id: UUID) {
        let key = id.uuidString
        usageCounts[key] = min((usageCounts[key] ?? 0) + 1, 999)
        lastUsedTimes[key] = Date().timeIntervalSinceReferenceDate
        defaults.set(usageCounts, forKey: Key.usage)
        defaults.set(lastUsedTimes, forKey: Key.lastUsed)
    }

    private func dropStats(for id: UUID) {
        let key = id.uuidString
        guard usageCounts[key] != nil || lastUsedTimes[key] != nil else { return }
        usageCounts[key] = nil
        lastUsedTimes[key] = nil
        defaults.set(usageCounts, forKey: Key.usage)
        defaults.set(lastUsedTimes, forKey: Key.lastUsed)
    }

    // MARK: - Panel frame

    var panelFrame: CGRect? {
        get {
            guard let raw = defaults.string(forKey: Key.panelFrame) else { return nil }
            let parts = raw.split(separator: "|").compactMap { Double($0) }
            guard parts.count == 4 else { return nil }
            return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
        }
        set {
            guard let newValue else {
                if defaults.string(forKey: Key.panelFrame) != nil {
                    defaults.removeObject(forKey: Key.panelFrame)
                }
                return
            }
            let encoded = "\(newValue.origin.x)|\(newValue.origin.y)|\(newValue.width)|\(newValue.height)"
            guard defaults.string(forKey: Key.panelFrame) != encoded else { return }
            defaults.set(encoded, forKey: Key.panelFrame)
        }
    }

    // MARK: - Search

    /// Empty query → library order (`sortIndex`), which is exactly what the panel's
    /// ⌘↑/⌘↓ edits. Sorting by recency here instead would make a move invisible for
    /// any recently used snippet, so 排序 would look broken; recency still nudges the
    /// RANKED results below through `score`.
    func search(_ query: String) -> [Snippet] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return snippets }
        let tokens = trimmed.lowercased().split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return snippets }
        var scored: [(snippet: Snippet, score: Int)] = []
        for snippet in snippets {
            if let score = score(snippet: snippet, tokens: tokens) {
                scored.append((snippet, score))
            }
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.snippet.sortIndex != rhs.snippet.sortIndex {
                return lhs.snippet.sortIndex < rhs.snippet.sortIndex
            }
            return lhs.snippet.displayTitle.localizedStandardCompare(rhs.snippet.displayTitle)
                == .orderedAscending
        }.map(\.snippet)
    }

    /// Every token must land in at least one field, and the field it lands in sets
    /// the tier: keyword (40s) beats name (20s) beats content (6). Frequent
    /// snippets add a capped nudge so they win ties without burying an exact hit.
    private func score(snippet: Snippet, tokens: [String]) -> Int? {
        let keyword = snippet.normalizedKeyword
        let keywordPinyin = pinyinForms(keyword)
        let name = snippet.name.lowercased()
        let namePinyin = pinyinForms(snippet.name)
        let content = snippet.content.lowercased()
        var total = 0
        for token in tokens {
            var best = 0
            if keyword == token {
                best = 48
            } else if keyword.hasPrefix(token) {
                best = 40
            } else if keyword.contains(token) {
                best = 30
            } else if hasPrefix(token, in: keywordPinyin) {
                best = 26
            } else if keywordPinyin.contains(token) {
                best = 22
            } else if name.hasPrefix(token) {
                best = 20
            } else if name.contains(token) {
                best = 16
            } else if hasPrefix(token, in: namePinyin) {
                best = 14
            } else if namePinyin.contains(token) {
                best = 11
            } else if content.contains(token) {
                best = 6
            }
            guard best > 0 else { return nil }
            total += best
        }
        return total + min(usageCount(for: snippet.id), 4)
    }

    /// Any space-separated pinyin form starts with the token ("qian ming" + "qi").
    private func hasPrefix(_ token: String, in forms: String) -> Bool {
        guard !forms.isEmpty else { return false }
        if forms.hasPrefix(token) { return true }
        return forms.split(separator: " ").contains { $0.hasPrefix(token) }
    }

    /// "邮箱签名" → "you xiang qian ming youxiangqianming yxqm"; empty for pure-ASCII
    /// text (the raw field already matches). Same recipe as AppIndex.pinyinAliases.
    private func pinyinForms(_ text: String) -> String {
        if let cached = pinyinCache[text] { return cached }
        let forms = Self.pinyinForms(text)
        if pinyinCache.count > Self.pinyinCacheLimit { pinyinCache.removeAll() }
        pinyinCache[text] = forms
        return forms
    }

    private nonisolated static func pinyinForms(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value > 0x7F }) else { return "" }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable as CFMutableString, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable as CFMutableString, nil, kCFStringTransformStripDiacritics, false)
        let spoken = (mutable as String).lowercased()
        let compact = spoken.replacingOccurrences(of: " ", with: "")
        let initials = spoken.split(separator: " ").compactMap(\.first).map(String.init).joined()
        var forms = [spoken]
        if compact != spoken { forms.append(compact) }
        if !initials.isEmpty, initials != compact { forms.append(initials) }
        return forms.joined(separator: " ")
    }
}
