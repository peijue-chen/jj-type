//
//  NoteStore.swift
//  jj-type
//
//  Storage + CRUD for 笔记, on the ClipboardHistoryService architecture:
//  `~/Library/Application Support/JJType/Notes/` holding
//   * `index.json`   — one metadata row per note, newest first (no body),
//   * `folders.json` — the notebook folders, array order = display order,
//   * `<uuid>.txt`   — the PLAIN projection of every body (always present),
//   * `<uuid>.md`    — the markdown body, only when it carries more than text,
//   * `attachments/<uuid>/` — the image bytes that markdown references,
//  coalesced 0.3 s writes on a serial utility queue, a hard cap of 1000 UNPINNED
//  live notes, a 30-day 最近删除 bin, and an orphan sweep at load.
//
//  The `.txt` is written even for a rich note on purpose: it is what search, list
//  previews, tags and character counts read, so the store never has to parse a body to
//  paint a row, and a note whose markdown sidecar is lost still keeps its words.
//
//  Storage is MARKDOWN + image files rather than RTFD because this SDK's RTFD WRITER
//  drops attachments (measured: `data(from:)` with `.rtfd` on a body holding a 500 KB
//  PNG hands back 452 bytes and reads back with zero attachments), and `NSAttributedString`
//  exposes no `writeURL`/RTFD writer on macOS at all. Markdown is what `NoteDocument`
//  already serializes for export, so one writer covers store, export and re-import.
//
//  The failure mode this module exists to prevent is DATA LOSS, so three rules
//  hold:
//   1. an index that will not decode is ARCHIVED to `index.json.corrupt-<stamp>`
//      and the note set is REBUILT from the surviving `.txt` bodies — an empty
//      store is never written over a readable one;
//   2. a row whose body file is gone is dropped, but a body that exists and only
//      fails to READ is skipped for this session AND its file is protected from
//      the orphan sweep (a transient IO error must not destroy a note);
//   3. nothing is ever deleted from disk that the in-memory list does not already
//      consider removed.
//
//  Deleting a note is a TWO-step path now: `trash(_:)` only stamps `deletedDate`
//  (undoable from 最近删除), and only `purge(_:)`/`emptyTrash()`/the retention sweep
//  touch the files. `remove` is kept as the direct purge for the trim and the
//  already-trashed row case.
//
//  The load runs synchronously in `init` on purpose: the store is a lazy
//  singleton created the first time a note surface is opened (not at launch), the
//  index is a few KB of metadata and the bodies are small text files, so one
//  short read beats the "panel opened before the async load finished, then a save
//  wrote an empty index" race. Only deletion/reconcile work goes to the queue.
//

import AppKit

extension Notification.Name {
    /// Posted after every note-set change (add / edit / pin / delete / clear /
    /// rebuild) so the panel, a settings page or the menu can refresh.
    static let notesChanged = Notification.Name("jjtype.notes.changed")
}

/// User-facing store failures (Chinese, like every other string in the app).
nonisolated enum NoteStoreError: LocalizedError, Sendable {
    case nothingToExport
    case writeFailed(String)
    case nothingToImport

    var errorDescription: String? {
        switch self {
        case .nothingToExport:
            return "还没有任何便签可导出"
        case .writeFailed(let reason):
            return "导出便签失败：\(reason)"
        case .nothingToImport:
            return "没有可导入的便签文件（支持 .md / .txt / .html / .rtf / .rtfd）"
        }
    }
}

/// One image belonging to a rich body: the bare name the markdown references plus its
/// bytes. The store keeps them under `attachments/<uuid>/`, an export bundle under
/// `assets/` — the name is the whole contract between the two layers.
nonisolated struct NoteAsset: Sendable {
    let name: String
    let data: Data
}

/// What one import run did, in the words the toast shows. `folderNames` counts only
/// folders the import CREATED, so re-importing the same bundle says "24 条" rather
/// than claiming it made the folder again.
nonisolated struct NoteImportReport: Sendable {
    var notes = 0
    var folders = 0
    var skipped = 0
    var images = 0
    /// File names that produced nothing, newest last, capped so a failed bulk import
    /// of 400 files cannot build a 400-line alert.
    var failures: [String] = []

    var summary: String {
        var parts = ["\(notes) 条便签"]
        if folders > 0 { parts.append("\(folders) 个文件夹") }
        if images > 0 { parts.append("\(images) 张图片") }
        if skipped > 0 { parts.append("跳过 \(skipped) 个文件") }
        if !failures.isEmpty { parts.append("\(failures.count) 个文件读取失败") }
        return parts.joined(separator: " · ")
    }
}

@MainActor
final class NoteStore {
    static let shared = NoteStore()

    /// Hard cap on NON-PINNED notes; pinned notes are the user's explicit keep
    /// list and never fall out of the store.
    static let noteLimit = 1000

    /// Newest first. The panel renders `displayNotes` / `search(_:)` instead.
    /// Includes the trashed rows — every surface reads them through `notes(in:)`.
    private(set) var notes: [Note] = []

    /// Array order IS the display order (the 上移/下移 arrows move a row, nothing else
    /// sorts it), because a user who puts 「工作」 first expects it to stay first.
    private(set) var folders: [NoteFolder] = []

    /// The folder the ⌥N window opens into when it creates a note. `-1` = the notebook
    /// root; a UUID string = that folder. Persisted so a session in 「会议」 does not
    /// silently start filing into root the next time.
    private static let scopeKey = "jjtype.notes.scope"

    let directory: URL
    private let indexURL: URL
    private let foldersURL: URL
    private let ioQueue = DispatchQueue(label: "com.aigens.jj-type.notes.io", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private var pendingFolderSave: DispatchWorkItem?
    private static let saveDelay: TimeInterval = 0.3

    /// Sidecar names that existed but could not be read at load time: the orphan
    /// sweep must leave them alone.
    private var protectedBodies: Set<String> = []
    /// Search keys are transliterated once per note and dropped whenever the set
    /// changes — filtering must never re-run CFStringTransform per keystroke.
    private var keyCache: [UUID: NoteSearch.Keys] = [:]

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                              in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        directory = support.appendingPathComponent("JJType/Notes", isDirectory: true)
        indexURL = directory.appendingPathComponent("index.json")
        foldersURL = directory.appendingPathComponent("folders.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        loadFolders()
        load()
        purgeExpiredTrash()
    }

    // MARK: - Reads

    /// Live rows only, pinned first then most recently edited — the single ordering every
    /// non-trash surface renders (Apple Notes sorts by edit time, so editing an old note
    /// moves it back to the top of its section). A trashed note must not appear anywhere
    /// except 最近删除, and it must not hold a slot in the FIFO trim either.
    var displayNotes: [Note] {
        let live = notes.filter { !$0.isTrashed }
        let pinned = live.filter(\.pinned).sorted { $0.modified > $1.modified }
        let rest = live.filter { !$0.pinned }.sorted { $0.modified > $1.modified }
        return pinned + rest
    }

    /// 最近删除, newest deletion first (that is the order an undo list wants).
    var trashedNotes: [Note] {
        notes.filter(\.isTrashed).sorted { ($0.deletedDate ?? .distantPast) > ($1.deletedDate ?? .distantPast) }
    }

    /// The rows one scope shows, unfiltered by search.
    func notes(in scope: NoteScope) -> [Note] {
        switch scope {
        case .all: return displayNotes
        case .pinned: return displayNotes.filter(\.pinned)
        case .folder(let id): return displayNotes.filter { $0.folderID == id }
        case .trash: return trashedNotes
        }
    }

    func count(in scope: NoteScope) -> Int { notes(in: scope).count }

    func folder(withID id: UUID?) -> NoteFolder? {
        guard let id else { return nil }
        return folders.first { $0.id == id }
    }

    func folderName(for note: Note) -> String { folder(withID: note.folderID)?.name ?? "" }

    func note(withID id: UUID) -> Note? {
        notes.first { $0.id == id }
    }

    var totalCount: Int { notes.filter { !$0.isTrashed }.count }

    var totalCharacters: Int {
        notes.filter { !$0.isTrashed }.reduce(0) { $0 + $1.characterCount }
    }

    /// Pinned-first, then newest, filtered by `NoteSearch`.
    func search(_ query: String) -> [Note] {
        filtered(query, in: displayNotes)
    }

    /// Scope-aware filter — the list column calls this, never the unscoped one, or a
    /// search in 「工作」 would quietly show notes from other folders.
    func search(_ query: String, in scope: NoteScope) -> [Note] {
        filtered(query, in: notes(in: scope))
    }

    private func filtered(_ query: String, in base: [Note]) -> [Note] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        return NoteSearch.search(base, query: trimmed) { self.keys(for: $0) }
    }

    private func keys(for note: Note) -> NoteSearch.Keys {
        if let cached = keyCache[note.id] { return cached }
        let built = NoteSearch.keys(for: note)
        keyCache[note.id] = built
        return built
    }

    // MARK: - Last scope

    /// Where the window should land on open. A stale UUID (the folder was deleted)
    /// decodes back to root rather than showing an empty column forever.
    var savedScope: NoteScope {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Self.scopeKey) else { return .all }
            if raw == "pinned" { return .pinned }
            if raw == "trash" { return .trash }
            if let id = UUID(uuidString: raw), folders.contains(where: { $0.id == id }) {
                return .folder(id)
            }
            return .all
        }
        set {
            let raw: String
            switch newValue {
            case .all: raw = "all"
            case .pinned: raw = "pinned"
            case .trash: raw = "trash"
            case .folder(let id): raw = id.uuidString
            }
            if UserDefaults.standard.string(forKey: Self.scopeKey) != raw {
                UserDefaults.standard.set(raw, forKey: Self.scopeKey)
            }
        }
    }

    // MARK: - Writes

    /// Adds a note (bodies are trimmed of surrounding whitespace; a blank note is
    /// never created). Returns nil when there was nothing to store.
    @discardableResult
    func add(text: String, pinned: Bool = false, folderID: UUID? = nil) -> Note? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        let note = Note(id: UUID(), date: Date(), text: body, pinned: pinned, folderID: folderID)
        notes.insert(note, at: 0)
        invalidateKeys()
        writeBody(body, for: note.id)
        trimToLimit()
        scheduleSave()
        notifyChanged()
        return note
    }

    /// Adds a rich body (images, tables, lists, headings). The plain projection rides
    /// along in the same call so the row is searchable before the blob even lands.
    @discardableResult
    func addBody(_ attributed: NSAttributedString,
                 pinned: Bool = false,
                 folderID: UUID? = nil) -> Note? {
        guard let projection = projectedBody(of: attributed) else { return nil }
        let note = Note(id: UUID(), date: Date(), text: projection.plain, pinned: pinned,
                        folderID: folderID, hasRichBody: projection.markdown != nil)
        notes.insert(note, at: 0)
        invalidateKeys()
        writeBody(projection.plain, for: note.id)
        writeRichBody(projection, for: note.id)
        trimToLimit()
        scheduleSave()
        notifyChanged()
        return note
    }

    /// Replaces a plain body and re-parses its `#tags`. The creation date stays put.
    /// An empty text is ignored on purpose — clearing the field is not a delete.
    func update(_ id: UUID, text: String) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, body != notes[index].text else { return }
        notes[index].text = body
        notes[index].tags = Note.tags(in: body)
        notes[index].modified = Date()
        // A plain rewrite means the body is text again: the rich sidecar goes with it,
        // or a stale blob would resurrect formatting the user just typed over.
        notes[index].hasRichBody = false
        invalidateKeys()
        writeBody(body, for: id)
        writeRichBody(markdown: nil, assets: [], for: id)
        scheduleSave()
        notifyChanged()
    }

    /// The editor's save path. `updated` is what the caller needs to know because an
    /// unchanged body must NOT re-date the row (the list sorts by `modified`, and a
    /// 0.5 s autosave timer that re-stamped the date would reorder the list under the
    /// user's cursor on every pause in typing).
    @discardableResult
    func updateBody(_ id: UUID, attributed: NSAttributedString) -> Bool {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return false }
        guard let projection = projectedBody(of: attributed) else { return false }
        // A formatting-only change (bold, colour, a list toggle) leaves the plain
        // projection byte-identical, so `modified` stays put and the row never jumps in
        // the list while the user is styling text — but the sidecar is still rewritten.
        let unchanged = projection.plain == notes[index].text
            && (projection.markdown != nil) == notes[index].hasRichBody
        let hadRichBody = notes[index].hasRichBody
        notes[index].text = projection.plain
        notes[index].tags = Note.tags(in: projection.plain)
        notes[index].hasRichBody = projection.markdown != nil
        if !unchanged { notes[index].modified = Date() }
        invalidateKeys()
        writeBody(projection.plain, for: id)
        // A plain note that was never rich has no sidecar to delete; skipping the
        // remove here keeps a 0.5 s autosave from queueing an IO delete per keystroke.
        if projection.markdown != nil || hadRichBody {
            writeRichBody(projection, for: id)
        }
        scheduleSave()
        if !unchanged { notifyChanged() }
        return !unchanged
    }

    /// What one body becomes: the `.txt` projection, plus — only when the document holds
    /// more than plain text — the markdown sidecar and the image bytes it references. nil
    /// when there is nothing to store (an image-less, whitespace-only document).
    ///
    /// A body that IS plain stores no markdown at all: the `.txt` alone round trips
    /// through `NoteRichText.plainBody`, and letting every typed paragraph grow a sidecar
    /// would double the file count for zero fidelity.
    private func projectedBody(of attributed: NSAttributedString)
        -> (plain: String, markdown: String?, assets: [NoteAsset])? {
        let plain = NoteRichText.plainProjection(of: attributed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty else { return nil }
        guard !NoteRichText.isPlain(attributed) else { return (plain, nil, []) }
        var index = 0
        var assets: [NoteAsset] = []
        let markdown = NoteDocument.markdown(of: attributed) { data, ext in
            index += 1
            let name = "img-\(index).\(ext)"
            assets.append(NoteAsset(name: name, data: data))
            return name
        }
        return (plain, markdown, assets)
    }

    /// The body to paint in the editor: the rich blob when one exists, else the plain
    /// text. A missing/unreadable blob falls back to the projection rather than opening
    /// an empty note over a row that clearly has words.
    func body(for id: UUID) -> NSAttributedString? {
        guard let note = note(withID: id) else { return nil }
        if note.hasRichBody, let rich = richBody(for: id) { return rich }
        return NoteRichText.plainBody(note.text)
    }

    func richBody(for id: UUID) -> NSAttributedString? {
        guard let markdown = try? String(contentsOf: richBodyURL(for: id), encoding: .utf8) else {
            return nil
        }
        let directory = attachmentsURL(for: id)
        return NoteRichText.attributed(markdown: markdown) { ref in
            // The markdown this store writes uses BARE names; a `../` or an absolute path
            // from a hand-edited sidecar must not escape the note's own folder.
            let name = (ref as NSString).lastPathComponent
            guard !name.isEmpty, let data = try? Data(contentsOf: directory.appendingPathComponent(name))
            else { return nil }
            return data
        }
    }

    /// Direct removal (the FIFO trim, a row already in the trash, and the no-body case
    /// where there is nothing left to bin).
    func remove(_ id: UUID) {
        remove([id])
    }

    /// Batch permanent removal for multi-selection: one index write, one notification,
    /// one batch delete on the IO queue.
    func remove(_ ids: [UUID]) {
        let wanted = Set(ids)
        guard !wanted.isEmpty else { return }
        let doomed = notes.filter { wanted.contains($0.id) }
        guard !doomed.isEmpty else { return }
        notes.removeAll { wanted.contains($0.id) }
        invalidateKeys()
        for note in doomed {
            protectedBodies.remove(bodyFileName(for: note.id))
            protectedBodies.remove(richBodyFileName(for: note.id))
            protectedBodies.remove(attachmentsFileName(for: note.id))
        }
        scheduleSave()
        deleteBodies(doomed)
        notifyChanged()
    }

    // MARK: - Trash (最近删除)

    /// ⌘⌫ on a note. Idempotent, and a note already binned stays where it was.
    func trash(_ id: UUID) {
        _ = trash([id])
    }

    /// Batch move to 最近删除 with ONE shared timestamp so multi-selected rows stay
    /// in a stable deletion order. Returns how many rows actually changed.
    @discardableResult
    func trash(_ ids: [UUID]) -> Int {
        let wanted = Set(ids)
        guard !wanted.isEmpty else { return 0 }
        let now = Date()
        var changed = 0
        for index in notes.indices where wanted.contains(notes[index].id) && !notes[index].isTrashed {
            notes[index].deletedDate = now
            notes[index].pinned = false
            changed += 1
        }
        guard changed > 0 else { return 0 }
        invalidateKeys()
        scheduleSave()
        notifyChanged()
        return changed
    }

    /// Brings a note back. Its folder survives the trip, so restoring to 「工作」
    /// puts it there rather than dumping it at the root.
    func restore(_ id: UUID) {
        _ = restore([id])
    }

    @discardableResult
    func restore(_ ids: [UUID]) -> Int {
        let wanted = Set(ids)
        guard !wanted.isEmpty else { return 0 }
        var changed = 0
        for index in notes.indices where wanted.contains(notes[index].id) && notes[index].isTrashed {
            notes[index].deletedDate = nil
            changed += 1
        }
        guard changed > 0 else { return 0 }
        invalidateKeys()
        scheduleSave()
        notifyChanged()
        return changed
    }

    func emptyTrash() {
        let doomed = trashedNotes
        guard !doomed.isEmpty else { return }
        notes.removeAll { $0.isTrashed }
        invalidateKeys()
        for note in doomed {
            protectedBodies.remove(bodyFileName(for: note.id))
            protectedBodies.remove(richBodyFileName(for: note.id))
            protectedBodies.remove(attachmentsFileName(for: note.id))
        }
        scheduleSave()
        deleteBodies(doomed)
        notifyChanged()
    }

    /// The 30-day bin: called once per launch, and the ONLY place rows vanish without
    /// an explicit user delete.
    func purgeExpiredTrash(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Double(Note.trashRetentionDays) * 86_400)
        // A row with no `deletedDate` was never binned, so it is never doomed here.
        let doomed = notes.filter { ($0.deletedDate ?? now) < cutoff }
        guard !doomed.isEmpty else { return }
        notes.removeAll { note in doomed.contains(where: { $0.id == note.id }) }
        invalidateKeys()
        scheduleSave()
        deleteBodies(doomed)
    }

    @discardableResult
    func togglePin(_ id: UUID) -> Bool? {
        guard let index = notes.firstIndex(where: { $0.id == id }), !notes[index].isTrashed else {
            return nil
        }
        notes[index].pinned.toggle()
        let pinned = notes[index].pinned
        // Pin order changed: keep the list newest-first and let `displayNotes`
        // float the pinned rows, so no re-sort is needed here.
        scheduleSave()
        notifyChanged()
        return pinned
    }

    /// Batch pin/unpin for multi-selection. Trashed notes are skipped (the bin is
    /// read-only) and the index is written once.
    @discardableResult
    func setPinned(_ ids: [UUID], pinned: Bool) -> Int {
        let wanted = Set(ids)
        guard !wanted.isEmpty else { return 0 }
        var changed = 0
        for index in notes.indices where wanted.contains(notes[index].id)
            && !notes[index].isTrashed && notes[index].pinned != pinned {
            notes[index].pinned = pinned
            changed += 1
        }
        guard changed > 0 else { return 0 }
        scheduleSave()
        notifyChanged()
        return changed
    }

    /// ⇧⌘⌫: every unpinned LIVE note goes to the bin (not purged — the trash is the
    /// only safe reading of "clear" for a notebook), pinned rows stay.
    func clearUnpinned() {
        let doomed = notes.filter { !$0.pinned && !$0.isTrashed }
        guard !doomed.isEmpty else { return }
        let now = Date()
        for note in doomed {
            guard let index = notes.firstIndex(where: { $0.id == note.id }) else { continue }
            notes[index].deletedDate = now
            notes[index].pinned = false
        }
        invalidateKeys()
        scheduleSave()
        notifyChanged()
    }

    // MARK: - Folder membership

    /// Moves one note; nil folder = the notebook root. `modified` deliberately does NOT
    /// move: filing a note is not editing it.
    func move(_ id: UUID, to folderID: UUID?) {
        guard let index = notes.firstIndex(where: { $0.id == id }),
              folderID == nil || folders.contains(where: { $0.id == folderID }) else { return }
        guard notes[index].folderID != folderID else { return }
        notes[index].folderID = folderID
        scheduleSave()
        notifyChanged()
    }

    /// Bulk move (a drag, or 全选 → 移动到). Returns how many rows actually changed.
    @discardableResult
    func move(_ ids: [UUID], to folderID: UUID?) -> Int {
        guard folderID == nil || folders.contains(where: { $0.id == folderID }) else { return 0 }
        let wanted = Set(ids)
        var changed = 0
        for index in notes.indices where wanted.contains(notes[index].id)
            && notes[index].folderID != folderID {
            notes[index].folderID = folderID
            changed += 1
        }
        guard changed > 0 else { return 0 }
        scheduleSave()
        notifyChanged()
        return changed
    }

    // MARK: - Folder CRUD

    /// Duplicate names are allowed (Apple Notes permits it, and rejecting one with an
    /// alert would be worse than two folders a row badge can tell apart), but blank and
    /// whitespace-only names are refused so no folder can be created invisible.
    @discardableResult
    func addFolder(name raw: String) -> NoteFolder? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let folder = NoteFolder(name: String(name.prefix(40)))
        folders.append(folder)
        scheduleFolderSave()
        notifyChanged()
        return folder
    }

    func renameFolder(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = folders.firstIndex(where: { $0.id == id }) else { return }
        let updated = String(trimmed.prefix(40))
        guard folders[index].name != updated else { return }
        folders[index].name = updated
        scheduleFolderSave()
        notifyChanged()
    }

    func moveFolder(_ id: UUID, up: Bool) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        let target = up ? index - 1 : index + 1
        guard folders.indices.contains(target) else { return }
        folders.swapAt(index, target)
        scheduleFolderSave()
        notifyChanged()
    }

    /// Deletes a FOLDER only. Its notes fall back to the notebook root rather than
    /// following it into the bin — losing the container must never lose the content,
    /// and a folder is the one thing here the user can recreate in ten seconds.
    func deleteFolder(_ id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders.remove(at: index)
        var moved = 0
        for note in notes where note.folderID == id {
            guard let row = notes.firstIndex(where: { $0.id == note.id }) else { continue }
            notes[row].folderID = nil
            moved += 1
        }
        if savedScope == .folder(id) { savedScope = .all }
        scheduleFolderSave()
        if moved > 0 { scheduleSave() }
        invalidateKeys()
        notifyChanged()
    }

    /// Called at quit so a note saved a millisecond earlier is not still sitting
    /// in the coalescing window. During editing the IO stays on the queue (never
    /// sync — the main thread must not block), but at quit there is no UI left to
    /// protect, so the queue is DRAINED: enqueuing the write and returning immediately
    /// meant a note saved just before termination could be dropped with the process.
    /// A bounded wait, never `ioQueue.sync`, so a stalled disk cannot hang teardown.
    func flushPendingWrites() {
        pendingFolderSave?.cancel()
        performFolderSave()
        scheduleSave(immediate: true)
        let drained = DispatchSemaphore(value: 0)
        ioQueue.async { drained.signal() }
        if drained.wait(timeout: .now() + 2) == .timedOut {
            NSLog("[JJType] note flush timed out — the newest note may not be on disk")
        }
    }

    // MARK: - Export

    /// One FILE PER NOTE under `directory`, in subfolders that mirror the notebook's own
    /// folders (`工作/2026-12-30 1430 - 项目计划.md`), plus a shared `assets/` for
    /// Markdown/HTML images. One file per note is what makes a bundle re-importable as
    /// notes instead of one enormous document. Returns the note count written.
    ///
    /// Rendering runs on the main actor because it walks `NSAttributedString`s; only the
    /// bytes go to a detached task, because `Data` is Sendable and an attributed string
    /// is not.
    @discardableResult
    func export(to directory: URL,
                format: NoteDocument.Format,
                subset: [Note]? = nil) async throws -> Int {
        let rows = (subset ?? displayNotes).sorted { $0.date < $1.date }
        guard !rows.isEmpty else { throw NoteStoreError.nothingToExport }
        var payloads: [(path: String, data: Data)] = []
        var entries: [(title: String, link: String, folder: String, date: Date)] = []
        var taken = Set<String>()
        var unreadable = 0

        for note in rows {
            guard let attributed = body(for: note.id) else { unreadable += 1; continue }
            let stamp = Self.exportStamp(note.date)
            let stem = Self.exportStem(for: note)
            let folder = folderName(for: note).sanitizedPathComponent
            let file = Self.unique("\(stamp) - \(stem).\(format.fileExtension)", in: &taken)
            let relative = folder.isEmpty ? file : "\(folder)/\(file)"
            entries.append((stem, relative, folderName(for: note), note.date))

            switch format {
            case .plainText:
                payloads.append((relative, Data(note.text.utf8)))
            case .markdown, .html:
                var imageIndex = 0
                // Notes in a folder live one level below the shared assets root. The
                // old flat `assets/…` reference resolved to `folder/assets/…` (missing),
                // so folder exports showed broken images and re-import dropped them.
                let assetPrefix = folder.isEmpty ? "assets" : "../assets"
                let assetBase = "\(stamp)-\(note.id.uuidString.prefix(8))"
                let markdown = NoteDocument.markdown(of: attributed) { data, ext in
                    imageIndex += 1
                    let file = "\(assetBase)-\(imageIndex).\(ext)"
                    payloads.append(("assets/\(file)", data))
                    return "\(assetPrefix)/\(file)"
                }
                if format == .markdown {
                    payloads.append((relative, Data(markdown.utf8)))
                } else {
                    payloads.append((relative, Data(NoteDocument.html(markdown: markdown,
                                                                    title: stem).utf8)))
                }
            }
        }
        guard !payloads.isEmpty else {
            throw NoteStoreError.writeFailed("所有便签正文都无法读取")
        }

        if format == .html {
            payloads.append(("index.html", Data(Self.htmlIndex(entries: entries).utf8)))
        }

        let snapshot = payloads
        let root = directory
        try await Task.detached(priority: .userInitiated) {
            let writer = FileManager.default
            for payload in snapshot {
                let url = root.appendingPathComponent(payload.path)
                try? writer.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
                do {
                    try payload.data.write(to: url, options: .atomic)
                } catch {
                    throw NoteStoreError.writeFailed(
                        "\(payload.path)：\(error.localizedDescription)")
                }
            }
        }.value
        return rows.count - unreadable
    }

    /// `yyyy-MM-dd HHmm`, the file-name prefix import reads back as the note date.
    private nonisolated static func exportStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return formatter.string(from: date)
    }

    /// File stem from the body's first line, so an exported folder is browsable in Finder
    /// without opening anything.
    private nonisolated static func exportStem(for note: Note) -> String {
        let head = note.text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
        let slug = String(head).sanitizedPathComponent
        return slug.isEmpty ? "便签" : String(slug.prefix(40))
    }

    private nonisolated static func unique(_ name: String, in taken: inout Set<String>) -> String {
        guard taken.contains(name) else {
            taken.insert(name)
            return name
        }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        while counter < 1000 {
            let candidate = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
            if !taken.contains(candidate) {
                taken.insert(candidate)
                return candidate
            }
            counter += 1
        }
        let fallback = "\(base)-\(UUID().uuidString).\(ext)"
        taken.insert(fallback)
        return fallback
    }

    /// Landing page for an HTML bundle: one link per note, newest first.
    nonisolated static func htmlIndex(entries: [(title: String, link: String,
                                                folder: String, date: Date)]) -> String {
        var body = "<h1>JJType 便签</h1>\n<p class=\"note-meta\">\(entries.count) 条</p>\n"
        for entry in entries.reversed() {
            let link = entry.link.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
                ?? entry.link
            let stamp = exportStamp(entry.date)
            let badge = entry.folder.isEmpty ? "" : " · \(NoteDocument.escapeHTML(entry.folder))"
            body += "<p class=\"note\"><a href=\"\(link)\">\(NoteDocument.escapeHTML(entry.title))</a>"
                + "<span class=\"note-meta\"> · \(stamp)\(badge)</span></p>\n"
        }
        return NoteDocument.html(markdown: "", title: "JJType 便签")
            .replacingOccurrences(of: "</body>", with: body + "</body>")
    }

    /// Newest-first `## yyyy-MM-dd HH:mm` Markdown document — the single-file shape a
    /// settings page or a quick "copy everything out" still wants.
    nonisolated static func markdown(for notes: [Note]) -> String {
        // Local formatters: `markdown(for:)` runs off the main actor and
        // DateFormatter is not Sendable.
        let heading = DateFormatter()
        heading.locale = Locale(identifier: "en_US_POSIX")
        heading.dateFormat = "yyyy-MM-dd HH:mm"
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH:mm"

        var lines: [String] = ["# JJType 便签", "",
                               "共 \(notes.count) 条 · 导出时间 \(stamp.string(from: Date()))", ""]
        for note in notes {
            lines.append("## \(heading.string(from: note.date))")
            lines.append("")
            if note.pinned { lines.append("> 已置顶") }
            if !note.tags.isEmpty { lines.append(note.tagText) }
            if note.pinned || !note.tags.isEmpty { lines.append("") }
            lines.append(note.text)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Import

    /// Imports notes from files or folders (`.md` / `.txt` / `.html` / `.rtf` / `.rtfd`).
    /// A subfolder becomes a notebook folder of the same name, so re-importing a bundle
    /// this app exported restores its shape. `rootURL` is the picked item, which is what
    /// makes relative `assets/…` image references resolvable.
    @discardableResult
    func importNotes(from urls: [URL]) async throws -> NoteImportReport {
        let files = await Task.detached(priority: .userInitiated) {
            NoteImport.files(in: urls)
        }.value
        guard !files.isEmpty else { throw NoteStoreError.nothingToImport }
        var report = NoteImportReport()
        var newNotes: [Note] = []
        var folderCache: [String: UUID] = [:]
        var folderAdds: [NoteFolder] = []

        let roots = urls
        for url in files {
            let root = roots.first(where: { url.path.hasPrefix($0.path) }) ?? url.deletingLastPathComponent()
            guard let draft = NoteImport.draft(for: url, rootURL: root) else {
                report.skipped += 1
                if report.failures.count < 6 { report.failures.append(url.lastPathComponent) }
                continue
            }
            // A folder name that already exists is REUSED — importing the same bundle
            // twice must not leave 「工作」 and 「工作 2」 side by side.
            let folderID: UUID? = draft.folderName.flatMap { name in
                if let cached = folderCache[name] { return cached }
                if let existing = folders.first(where: { $0.name == name })?.id {
                    folderCache[name] = existing
                    return existing
                }
                let folder = NoteFolder(name: name)
                folderCache[name] = folder.id
                folderAdds.append(folder)
                return folder.id
            }
            report.images += draft.imageCount
            let note = Note(id: UUID(),
                            date: draft.date ?? (draft.modified ?? Date()),
                            modified: draft.modified ?? draft.date ?? Date(),
                            text: draft.plain,
                            folderID: folderID,
                            hasRichBody: draft.markdown != nil)
            newNotes.append(note)
            writeBody(draft.plain, for: note.id)
            writeRichBody(markdown: draft.markdown, assets: draft.assets, for: note.id)
            report.notes += 1
        }
        report.folders = folderAdds.count
        guard report.notes > 0 else { throw NoteStoreError.nothingToImport }

        // Oldest imported note ends up at the front of a newest-first list.
        notes.insert(contentsOf: newNotes.sorted { $0.date > $1.date }, at: 0)
        folders.append(contentsOf: folderAdds)
        invalidateKeys()
        trimToLimit()
        scheduleFolderSave()
        scheduleSave()
        notifyChanged()
        return report
    }

    /// Default name for the export FOLDER the panel offers: `JJType-便签-20261230-1430`.
    static func suggestedExportName(at date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "JJType-便签-\(formatter.string(from: date))"
    }

    // MARK: - Load

    private func load() {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return }
        guard let data = try? Data(contentsOf: indexURL),
              let rows = try? JSONDecoder().decode([Note].self, from: data) else {
            archiveCorruptIndex()
            rebuildFromBodyFiles()
            return
        }
        let files = FileManager.default
        var loaded: [Note] = []
        loaded.reserveCapacity(rows.count)
        for row in rows {
            let body = bodyURL(for: row.id)
            guard files.fileExists(atPath: body.path) else { continue }
            guard let text = try? String(contentsOf: body, encoding: .utf8) else {
                // Unreadable right now: skip the ROW (never wipe the index) and
                // protect every sidecar belonging to it — protecting only .txt let the
                // orphan sweep delete its .md body and attachments folder.
                protectedBodies.insert(body.lastPathComponent)
                protectedBodies.insert(richBodyFileName(for: row.id))
                protectedBodies.insert(attachmentsFileName(for: row.id))
                continue
            }
            var note = row
            note.text = text
            // The body is the single source of truth for tags.
            note.tags = Note.tags(in: text)
            // A row claiming a sidecar that is no longer on disk opens as plain text
            // anyway (`body(for:)` falls back), but clearing the flag stops every later
            // save from trying to rewrite a body that cannot exist.
            if note.hasRichBody,
               !files.fileExists(atPath: richBodyURL(for: row.id).path) {
                note.hasRichBody = false
            }
            loaded.append(note)
        }
        notes = loaded.sorted { lhs, rhs in lhs.date > rhs.date }
        invalidateKeys()
        reconcileOrphanBodies()
    }

    /// Moves an undecodable index aside (never truncates it) so a later release
    /// can still read what was there, and rebuilds the list from the bodies.
    private func archiveCorruptIndex() {
        let index = indexURL
        let stamp = Date()
        ioQueue.async { [weak self] in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let archive = index.deletingLastPathComponent()
                .appendingPathComponent("index.json.corrupt-\(formatter.string(from: stamp))")
            do {
                try FileManager.default.moveItem(at: index, to: archive)
                NSLog("[JJType] note index unreadable, archived as %@", archive.lastPathComponent)
            } catch {
                NSLog("[JJType] note index archive failed: %@", error.localizedDescription)
            }
            self?.ensureDirectory()
        }
    }

    /// Recovery path after a lost index: every `<uuid>.txt` IS a note, so the set
    /// is rebuilt from disk (date = file modification time) instead of shipping
    /// an empty store.
    private func rebuildFromBodyFiles() {
        let directory = self.directory
        ioQueue.async { [weak self] in
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [])) ?? []
            var rebuilt: [Note] = []
            for url in files where url.pathExtension.lowercased() == "txt" {
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? Date()
                rebuilt.append(Note(id: id, date: modified, text: text))
            }
            let sorted = rebuilt.sorted { lhs, rhs in lhs.date > rhs.date }
            Task { @MainActor [weak self] in
                guard let self, self.notes.isEmpty, !sorted.isEmpty else { return }
                self.notes = sorted
                self.invalidateKeys()
                // Land a fresh, valid index right away: the archived one is gone.
                self.scheduleSave(immediate: true)
                self.notifyChanged()
            }
        }
    }

    /// Deletes `.txt` / `.md` sidecars and `attachments/<uuid>` folders no row references
    /// (a crash between the index write and the file delete, or a hand-edited index).
    /// Protected bodies are left alone. A trashed row still REFERENCES its bodies — that is
    /// the whole point of the bin — so the sweep only ever removes names no row mentions.
    private func reconcileOrphanBodies() {
        let referenced = Set(notes.flatMap {
            [bodyFileName(for: $0.id), richBodyFileName(for: $0.id), attachmentsFileName(for: $0.id)]
        })
        let protected = protectedBodies
        // A load that produced ZERO rows is "unknown", not "nothing exists" — the
        // sweep stays off so an empty/partial index can never justify deleting
        // every body on disk.
        guard !referenced.isEmpty || !protected.isEmpty else { return }
        let notesDir = self.directory
        let attachments = attachmentsRoot
        ioQueue.async {
            let files = ((try? FileManager.default.contentsOfDirectory(
                at: notesDir, includingPropertiesForKeys: nil, options: [])) ?? [])
                + ((try? FileManager.default.contentsOfDirectory(
                    at: attachments, includingPropertiesForKeys: nil, options: [])) ?? [])
            for url in files {
                let name = url.lastPathComponent
                let isBody = ["txt", "md"].contains(url.pathExtension.lowercased())
                // The attachment folders are swept by their uuid NAME (the directory
                // itself carries no extension), so a note with no images never grows one.
                let isAssetDir = url.pathExtension.isEmpty
                    && UUID(uuidString: name) != nil
                    && notesDir.appendingPathComponent("attachments").appendingPathComponent(name).path == url.path
                guard (isBody || isAssetDir),
                      !referenced.contains(name),
                      !protected.contains(name) else { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Persistence

    private func bodyFileName(for id: UUID) -> String { "\(id.uuidString).txt" }

    private func bodyURL(for id: UUID) -> URL {
        directory.appendingPathComponent(bodyFileName(for: id))
    }

    /// The markdown sidecar: a flat `.md` file, so the atomic writer, the orphan sweep and
    /// a person opening the Notes folder in any editor all work with no package handling.
    private func richBodyFileName(for id: UUID) -> String { "\(id.uuidString).md" }

    private func richBodyURL(for id: UUID) -> URL {
        directory.appendingPathComponent(richBodyFileName(for: id))
    }

    /// `Notes/attachments` — one uuid folder per note keeps image bytes out of the way of
    /// the `.txt`/`.md` sweep, which reads this directory's flat listing.
    private var attachmentsRoot: URL { directory.appendingPathComponent("attachments") }

    private func attachmentsFileName(for id: UUID) -> String { id.uuidString }

    private func attachmentsURL(for id: UUID) -> URL {
        attachmentsRoot.appendingPathComponent(id.uuidString)
    }

    /// `nonisolated` on purpose: the IO queue calls it before every write, and a
    /// main-actor method reached from that queue is both a warning and a race.
    /// Only immutable, Sendable state (`directory`) + FileManager are touched.
    private nonisolated func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Body write off the main actor, with the directory re-created first (a
    /// hand-deleted Notes folder used to swallow every later line in the log
    /// modules) and ONE retry, because a scratchpad write must not fail quietly.
    private func writeBody(_ text: String, for id: UUID) {
        let url = bodyURL(for: id)
        ioQueue.async { [weak self] in
            self?.ensureDirectory()
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                NSLog("[JJType] note body write failed: %@", error.localizedDescription)
                self?.ioQueue.asyncAfter(deadline: .now() + 0.5) {
                    self?.ensureDirectory()
                    do {
                        try text.write(to: url, atomically: true, encoding: .utf8)
                    } catch {
                        NSLog("[JJType] note body retry failed: %@", error.localizedDescription)
                        // Keep the index and the disk agreeing: a row whose body
                        // cannot be stored is dropped instead of pretending to
                        // exist (it would vanish on the next launch anyway).
                        Task { @MainActor [weak self] in
                            guard let self, self.notes.contains(where: { $0.id == id }) else { return }
                            self.notes.removeAll { $0.id == id }
                            self.invalidateKeys()
                            self.scheduleSave()
                            self.notifyChanged()
                        }
                    }
                }
            }
        }
    }

    /// The projection-shaped overload the two save paths call.
    private func writeRichBody(_ projection: (plain: String, markdown: String?, assets: [NoteAsset]),
                               for id: UUID) {
        writeRichBody(markdown: projection.markdown, assets: projection.assets, for: id)
    }

    /// nil markdown REMOVES the sidecar and its images: a body that went back to plain text
    /// must not leave a stale document behind that `body(for:)` would happily reopen.
    ///
    /// The image folder is replaced WHOLE rather than merged. A note that lost a picture
    /// would otherwise keep the orphaned `img-3.png` on disk forever, and since the markdown
    /// numbers its references by position, a stale file can be picked up by a new reference
    /// that means something else entirely.
    private func writeRichBody(markdown: String?, assets: [NoteAsset], for id: UUID) {
        let url = richBodyURL(for: id)
        let directory = attachmentsURL(for: id)
        if let markdown {
            ioQueue.async { [weak self] in
                self?.ensureDirectory()
                do {
                    try markdown.write(to: url, atomically: true, encoding: .utf8)
                } catch {
                    NSLog("[JJType] note markdown write failed: %@", error.localizedDescription)
                }
                let files = FileManager.default
                try? files.removeItem(at: directory)
                guard !assets.isEmpty else { return }
                do {
                    try files.createDirectory(at: directory, withIntermediateDirectories: true)
                    for asset in assets {
                        let name = (asset.name as NSString).lastPathComponent
                        guard !name.isEmpty else { continue }
                        try asset.data.write(to: directory.appendingPathComponent(name))
                    }
                } catch {
                    NSLog("[JJType] note attachment write failed: %@", error.localizedDescription)
                }
            }
            return
        }
        ioQueue.async {
            let files = FileManager.default
            if files.fileExists(atPath: url.path) { try? files.removeItem(at: url) }
            if files.fileExists(atPath: directory.path) { try? files.removeItem(at: directory) }
        }
    }

    private func deleteBodies(_ removed: [Note]) {
        guard !removed.isEmpty else { return }
        let names = removed.flatMap {
            [bodyFileName(for: $0.id), richBodyFileName(for: $0.id), attachmentsFileName(for: $0.id)]
        }
        let directory = self.directory
        ioQueue.async {
            let files = FileManager.default
            for name in names {
                try? files.removeItem(at: directory.appendingPathComponent(name))
                try? files.removeItem(at: directory.appendingPathComponent("attachments")
                    .appendingPathComponent(name))
            }
        }
    }

    private func scheduleSave(immediate: Bool = false) {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.performSave() }
        pendingSave = work
        if immediate {
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
        }
    }

    private func loadFolders() {
        guard let data = try? Data(contentsOf: foldersURL),
              let rows = try? JSONDecoder().decode([NoteFolder].self, from: data) else { return }
        // Unlike the note index, an undecodable folder file is left ALONE on disk: with
        // no folder list the notes still open, so rebuilding from bodies is unnecessary,
        // and overwriting a file we could not read would destroy names we cannot recover.
        folders = rows.filter { !$0.name.isEmpty }
    }

    private func scheduleFolderSave() {
        pendingFolderSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.performFolderSave() }
        pendingFolderSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
    }

    private func performFolderSave() {
        pendingFolderSave = nil
        let snapshot = folders
        let url = foldersURL
        ioQueue.async { [weak self] in
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            self?.ensureDirectory()
            try? data.write(to: url, options: .atomic)
        }
    }

    private func performSave() {
        pendingSave = nil
        let snapshot = notes
        let url = indexURL
        ioQueue.async { [weak self] in
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            self?.ensureDirectory()
            try? data.write(to: url, options: .atomic)
        }
    }

    /// FIFO trim over the UNPINNED, NON-TRASHED rows only, keeping the list's own order
    /// so a trim never shuffles what the panel is looking at. Trashed rows are exempt:
    /// they are on a 30-day timer, and evicting them early would delete a note the user
    /// can still see in 最近删除.
    private func trimToLimit() {
        guard notes.filter({ !$0.isTrashed }).count > Self.noteLimit else { return }
        var kept: [Note] = []
        kept.reserveCapacity(notes.count)
        var unpinned = 0
        var removed: [Note] = []
        for note in notes {
            if note.pinned || note.isTrashed {
                kept.append(note)
            } else if unpinned < Self.noteLimit {
                kept.append(note)
                unpinned += 1
            } else {
                removed.append(note)
            }
        }
        guard !removed.isEmpty else { return }
        notes = kept
        invalidateKeys()
        deleteBodies(removed)
    }

    private func invalidateKeys() {
        keyCache.removeAll()
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: .notesChanged, object: self)
    }
}
