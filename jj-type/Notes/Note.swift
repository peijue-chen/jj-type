//
//  Note.swift
//  jj-type
//
//  Quick-note model + the note search keys. The types are `nonisolated` and
//  `Sendable` (the ShareModels / Vault pattern) so an immutable note snapshot can
//  cross into the store's IO queue or a detached export task without ever
//  touching the main actor.
//
//  Searching follows the launcher's rules, not a new invention: every
//  whitespace-separated query token must appear somewhere, and Chinese text also
//  matches by FULL PINYIN and by per-syllable INITIALS, produced with the same
//  two-step CFStringTransform (`kCFStringTransformMandarinLatin` +
//  `kCFStringTransformStripDiacritics`) that `AppIndex.pinyinAliases` uses — so
//  「北京」 is found by "beijing", "bj" and "北京" alike.
//

import Foundation

/// One quick note.
///
/// The Codable shape is deliberately asymmetric: `encode(to:)` writes the INDEX
/// ROW only (id / dates / pinned / tags / folder) because the body lives in
/// `<uuid>.txt` (plus an optional `<uuid>.rtfd` rich sidecar), while `init(from:)`
/// accepts a record that carries no `text` key at all. Every key is read through
/// `decodeIfPresent` — a synthesized decoder treats each key as REQUIRED, so one
/// row written by an older build would fail the whole array decode and silently
/// wipe the user's notes (the `NetWatchConfig` lesson). That is also why
/// `folderID` / `modified` / `deletedDate` / `hasRichBody` all have fallbacks:
/// indexes written before the Apple-Notes-style rework decode into plain notes
/// instead of disappearing.
nonisolated struct Note: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    /// Creation time. Editing the body keeps it — notes are a journal, and a
    /// re-dated note would jump around the list.
    var date: Date
    /// When the body last changed. The list shows this (Apple Notes shows the edit
    /// time, not the creation time, and that is what a reader expects to sort by).
    var modified: Date
    /// The body as PLAIN TEXT. This stays the authoritative projection even for a
    /// rich note: search, previews, tags, character counts and the `.txt` export all
    /// read it, so a note never becomes unsearchable because it gained an image.
    var text: String
    /// Pinned notes sort to the top and are exempt from the FIFO trim.
    var pinned: Bool
    /// Cached projection of the `#` words inside `text`. `tags(in:)` is the ONE
    /// place the `#` syntax is interpreted.
    var tags: [String]
    /// Which folder the note lives in; nil = the notebook root (「所有便签」 still
    /// lists it). Folders are single-level by design — a hierarchy needs a tree
    /// control the row heights here cannot carry.
    var folderID: UUID?
    /// Set when the note moved to 最近删除; nil = a live note. A non-nil value is
    /// what keeps a trashed note out of every scope except the trash.
    var deletedDate: Date?
    /// True when `<uuid>.rtfd` holds a body richer than `text` (fonts, colours,
    /// lists, images, tables). The flag is what lets `load()` skip reading a
    /// sidecar for the overwhelmingly plain note.
    var hasRichBody: Bool

    init(id: UUID = UUID(),
         date: Date = Date(),
         modified: Date? = nil,
         text: String,
         pinned: Bool = false,
         tags: [String]? = nil,
         folderID: UUID? = nil,
         deletedDate: Date? = nil,
         hasRichBody: Bool = false) {
        self.id = id
        self.date = date
        self.modified = modified ?? date
        self.text = text
        self.pinned = pinned
        self.tags = tags ?? Note.tags(in: text)
        self.folderID = folderID
        self.deletedDate = deletedDate
        self.hasRichBody = hasRichBody
    }

    /// Trash membership is derived from the date, never a second boolean that can
    /// disagree with it.
    var isTrashed: Bool { deletedDate != nil }

    /// "最近删除" keeps a note for 30 days, then the purge sweep drops it for good.
    static let trashRetentionDays = 30

    // MARK: - Derived row values

    /// Single-line preview for a list row: the first non-blank line, whitespace
    /// collapsed, tail-truncated so one paragraph never pushes the rest out.
    var previewText: String {
        let line = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
        let folded = line.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\t", with: " ")
        guard folded.count > Self.previewCharacterLimit else { return folded }
        return String(folded.prefix(Self.previewCharacterLimit)) + "…"
    }

    /// Continuation line under the preview: the body AFTER its first non-blank line,
    /// folded onto one line. Empty for the common single-line note, so a short row
    /// collapses to preview + meta instead of showing a blank middle line.
    var excerptText: String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let head = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              head + 1 < lines.count else { return "" }
        let rest = lines[(head + 1)...]
            .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\t", with: " ") }
            .filter { !$0.isEmpty }
        let folded = rest.joined(separator: " · ")
        guard folded.count > Self.excerptCharacterLimit else { return folded }
        return String(folded.prefix(Self.excerptCharacterLimit)) + "…"
    }

    /// Whether the body continues past its first line, i.e. whether a row needs the
    /// excerpt label at all (a hidden label keeps a one-line row vertically tight).
    var hasExcerpt: Bool { !excerptText.isEmpty }

    var characterCount: Int { text.count }

    var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static let previewCharacterLimit = 160
    private static let excerptCharacterLimit = 120

    // MARK: - Tags

    /// The single tag parser: `#微信 #todo2`, longest 24 characters, at most 12
    /// tags, lower-cased, de-duplicated, first mention wins. A tag must START
    /// with a letter or a digit so a bare "#" or "#!" in prose stays prose.
    static func tags(in text: String) -> [String] {
        var found: [String] = []
        var candidate: String?
        func flush() {
            if let candidate, !candidate.isEmpty, candidate.count <= maxTagLength {
                let tag = candidate.lowercased()
                if !found.contains(tag) { found.append(tag) }
            }
            candidate = nil
        }
        for character in text {
            if character == "#" {
                flush()
                candidate = ""
            } else if candidate != nil, Self.isTagCharacter(character) {
                candidate?.append(character)
            } else {
                flush()
                if found.count >= maxTagCount { break }
            }
        }
        flush()
        return Array(found.prefix(maxTagCount))
    }

    private static func isTagCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "-"
    }

    static let maxTagLength = 24
    static let maxTagCount = 12

    /// Tags rendered the way they are searched and exported: `#a #b`.
    var tagText: String { tags.map { "#\($0)" }.joined(separator: " ") }

    /// At most `limit` tags for a row's meta line — a note with a dozen tags must
    /// not push its date off the row.
    func tagSummary(limit: Int = 3) -> String {
        guard !tags.isEmpty else { return "" }
        let shown = tags.prefix(limit).map { "#\($0)" }.joined(separator: " ")
        return tags.count > limit ? shown + " +\(tags.count - limit)" : shown
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case id, date, text, pinned, tags
        case folderID = "folder"
        case modified, deletedDate, hasRichBody
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A row that cannot be keyed or ordered is meaningless, so a missing id
        // falls back to a fresh UUID (the store then finds no matching body file
        // and drops the row) rather than throwing the whole array away.
        id = Self.decoded(UUID.self, container, .id, fallback: UUID())
        date = Self.decoded(Date.self, container, .date, fallback: Date())
        // Rows predating the rework have no `modified`; the creation date is the
        // only honest fallback, and it keeps the list ordering sane.
        let created = Self.decoded(Date.self, container, .modified, fallback: date)
        modified = created < date ? date : created
        let body = Self.decoded(String.self, container, .text, fallback: "")
        text = body
        pinned = Self.decoded(Bool.self, container, .pinned, fallback: false)
        // Older indexes have no tags key at all: derive them from the body (or
        // from the row's own text when the body is embedded).
        tags = Self.decoded([String].self, container, .tags, fallback: Note.tags(in: body))
        folderID = Self.decoded(UUID?.self, container, .folderID, fallback: nil)
        deletedDate = Self.decoded(Date?.self, container, .deletedDate, fallback: nil)
        hasRichBody = Self.decoded(Bool.self, container, .hasRichBody, fallback: false)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // `text` is intentionally NOT encoded: it is the sidecar `<uuid>.txt`'s
        // job (see NoteStore). Keeping the index metadata-only is what makes it
        // cheap to rewrite on every change.
        try container.encode(id, forKey: .id)
        try container.encode(date, forKey: .date)
        try container.encode(modified, forKey: .modified)
        try container.encode(pinned, forKey: .pinned)
        try container.encode(tags, forKey: .tags)
        try container.encodeIfPresent(folderID, forKey: .folderID)
        try container.encodeIfPresent(deletedDate, forKey: .deletedDate)
        if hasRichBody { try container.encode(hasRichBody, forKey: .hasRichBody) }
    }

    /// `decodeIfPresent` that ALSO swallows a type mismatch: a key present but
    /// unreadable degrades to the default instead of failing the record — one
    /// weird value must never take the whole note set down with it.
    private static func decoded<T: Decodable>(
        _ type: T.Type,
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys,
        fallback: @autoclosure () -> T
    ) -> T {
        (try? container.decodeIfPresent(type, forKey: key)) ?? nil ?? fallback()
    }
}

// MARK: - Folders and scopes

/// A user folder. Single level, array order = display order (the ↑/↓ rows in the
/// folders pane move it), and the same `decodeIfPresent`-per-key rule as `Note` so
/// one malformed record cannot take `folders.json` down with it.
nonisolated struct NoteFolder: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var date: Date

    init(id: UUID = UUID(), name: String, date: Date = Date()) {
        self.id = id
        self.name = name
        self.date = date
    }

    private enum CodingKeys: String, CodingKey { case id, name, date }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // An unkeyable folder is worse than useless (its notes would be orphaned
        // into a list row nobody can delete), so a missing id gets a fresh UUID and
        // the store drops the record when no body matches.
        id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? nil ?? UUID()
        name = ((try? container.decodeIfPresent(String.self, forKey: .name)) ?? nil) ?? ""
        date = (try? container.decodeIfPresent(Date.self, forKey: .date)) ?? nil ?? Date()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(date, forKey: .date)
    }
}

/// What the middle column is showing. The three smart scopes are the Apple Notes
/// "smart notebooks"; a folder scope filters to one `NoteFolder`.
nonisolated enum NoteScope: Equatable, Sendable {
    case all
    case pinned
    case folder(UUID)
    case trash

    /// Title for the list header / folder row.
    var title: String {
        switch self {
        case .all: return "所有便签"
        case .pinned: return "置顶便签"
        case .folder: return ""
        case .trash: return "最近删除"
        }
    }

    var symbolName: String {
        switch self {
        case .all: return "note.text"
        case .pinned: return "pin.fill"
        case .folder: return "folder"
        case .trash: return "trash"
        }
    }

    /// The trash is read-only for destructive shortcuts: ⌘⌫ purges there rather
    /// than re-trashing, and the FIFO trim never touches it.
    var isTrash: Bool {
        if case .trash = self { return true }
        return false
    }
}

// MARK: - Search

/// Query matching for notes. `keys(for:)` pre-computes every lower-cased /
/// transliterated form ONCE per note (the launcher lesson: never re-lower-case
/// and re-transliterate hundreds of bodies on every keystroke) so filtering is a
/// handful of `contains` calls per token.
nonisolated enum NoteSearch {

    /// Pre-built match keys for one note body.
    nonisolated struct Keys: Sendable, Equatable {
        /// Lower-cased body, newlines folded to spaces.
        let body: String
        /// Full pinyin of the body: spaced syllables + the space-free form.
        /// Empty for a pure-ASCII body (its text already matches directly).
        let pinyin: String
        /// Per-word initials of the body plus the pinyin syllable initials.
        let initials: String
        /// `#tag` words, lower-cased, space separated.
        let tags: String
    }

    /// Transliterating a megabyte-long paste on every keystroke would be absurd;
    /// the pinyin forms cover the head of the body, which is where a note's
    /// topic lives. The raw (unfolded) body is still searched in full.
    static let pinyinCharacterLimit = 4000

    static func keys(for note: Note) -> Keys {
        let folded = note.text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .lowercased()
        let head = folded.count > pinyinCharacterLimit
            ? String(folded.prefix(pinyinCharacterLimit))
            : folded
        let pinyin = pinyinForms(of: head)
        // `initials` gets both readings: the Latin words the user typed and the
        // syllable initials of the transliteration ("北京" → "bj").
        let initials = ([initialForms(of: head), initialForms(of: pinyin)]
            .filter { !$0.isEmpty })
            .joined(separator: " ")
        return Keys(body: folded,
                    pinyin: pinyin,
                    initials: initials,
                    tags: note.tags.map { "#\($0)" }.joined(separator: " "))
    }

    /// Tokens of a query (already lower-cased, empty runs dropped).
    static func tokens(for query: String) -> [String] {
        query.lowercased().split(separator: " ").map(String.init)
    }

    /// Every token must land somewhere. A `#token` only ever matches tags, so a
    /// tag query never accidentally hits a body that merely mentions the word.
    static func matches(keys: Keys, tokens: [String]) -> Bool {
        for token in tokens where !matches(keys: keys, token: token) { return false }
        return true
    }

    static func matches(keys: Keys, token rawToken: String) -> Bool {
        // Every field in `Keys` is lower-cased, so the token must be too — the
        // public entry points already fold, this keeps a direct call correct.
        let token = rawToken.lowercased()
        guard !token.isEmpty else { return true }
        if token.hasPrefix("#") {
            let bare = String(token.dropFirst())
            guard !bare.isEmpty else { return false }
            return keys.tags.split(separator: " ").contains(Substring(token))
                || keys.tags.contains(bare)
        }
        if keys.body.contains(token) { return true }
        if keys.tags.contains(token) { return true }
        if keys.pinyin.contains(token) { return true }
        // Initials are a letter soup: a one-letter token would match almost every
        // note, so short tokens must match from the front instead.
        if keys.initials.hasPrefix(token) { return true }
        return token.count >= 2 && keys.initials.contains(token)
    }

    static func matches(note: Note, query: String) -> Bool {
        let tokens = tokens(for: query)
        guard !tokens.isEmpty else { return true }
        return matches(keys: keys(for: note), tokens: tokens)
    }

    /// Filters, PRESERVING the caller's order (pinned first, then newest). Note
    /// lists are chronological, so relevance ranking would only shuffle them.
    static func search(_ notes: [Note], query: String, keys: (Note) -> Keys) -> [Note] {
        let tokens = tokens(for: query)
        guard !tokens.isEmpty else { return notes }
        return notes.filter { matches(keys: keys($0), tokens: tokens) }
    }

    static func search(_ notes: [Note], query: String) -> [Note] {
        search(notes, query: query, keys: keys(for:))
    }

    // MARK: - Transliteration

    /// "北京" → "bei jing beij". Returns "" for pure-ASCII input, so the
    /// transform only ever runs for text that needs it.
    static func pinyinForms(of text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value > 0x7F }) else { return "" }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable as CFMutableString, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable as CFMutableString, nil, kCFStringTransformStripDiacritics, false)
        let spoken = (mutable as String).lowercased()
        let compact = spoken.replacingOccurrences(of: " ", with: "")
        var forms = [spoken]
        if compact != spoken { forms.append(compact) }
        return forms.joined(separator: " ")
    }

    /// First character of every word: "google chrome" → "gc".
    static func initialForms(of text: String) -> String {
        text.split { !$0.isLetter && !$0.isNumber }
            .compactMap(\.first)
            .map { String($0).lowercased() }
            .joined()
    }
}

// MARK: - Row formatting

/// Display projections for a note row. `now:` / `calendar:` are injectable so the
/// boundaries (刚刚 → 分钟前 → 小时前 → 昨天 → 日期) are testable without a clock,
/// and the formatters are built per call on purpose — a shared `DateFormatter`
/// behind a `nonisolated` static would be mutable global state reachable off the
/// main actor (the `SnippetTemplate.format` decision).
nonisolated enum NoteFormat {
    /// Compact age label for a list row: "刚刚" / "12 分钟前" / "5 小时前" /
    /// "昨天 14:03" / "3月7日" / "2024年3月7日". A date in the future (clock skew,
    /// a note stamped from another machine) reads 刚刚 rather than a negative count.
    static func relativeDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 { return "刚刚" }
        if elapsed < 3600 { return "\(Int(elapsed / 60)) 分钟前" }
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(elapsed / 3600)) 小时前" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天 " + timeOfDay(date, calendar: calendar)
        }
        let year = calendar.component(.year, from: date)
        let day = "\(calendar.component(.month, from: date))月\(calendar.component(.day, from: date))日"
        return year == calendar.component(.year, from: now) ? day : "\(year)年\(day)"
    }

    /// Absolute timestamp for a row's tooltip, where the compact label is
    /// deliberately vague.
    static func fullDate(_ date: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// Character count in the unit a Chinese reader scans past: "812 字" / "1.4k 字".
    static func characterCount(_ count: Int) -> String {
        guard count >= 10_000 else { return "\(count) 字" }
        return String(format: "%.1fk 字", Double(count) / 1000)
    }

    private static func timeOfDay(_ date: Date, calendar: Calendar) -> String {
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        return String(format: "%02d:%02d", hour, minute)
    }
}
