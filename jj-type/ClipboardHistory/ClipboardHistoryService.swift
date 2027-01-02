//
//  ClipboardHistoryService.swift
//  jj-type
//
//  Background clipboard recorder: polls NSPasteboard.changeCount on the main
//  run loop (O(1) check every 0.5 s) and persists text, image and FILE entries,
//  newest first, capped at 500 (FIFO). Concealed / transient payloads (password
//  managers) are skipped by design; a file copy is stored as paths + metadata
//  only (`ClipboardFileRecord`), never as a payload. Our own write-backs are
//  suppressed by snapshotting the changeCount around them.
//
//  Storage: ~/Library/Application Support/JJType/ClipboardHistory/ with
//  index.json (the entry array) plus one <uuid>.png per image entry. Saves are
//  coalesced (0.3 s) onto a serial utility queue; image files orphaned by a
//  crash mid-trim are reconciled away at the next launch.
//

import AppKit
import CoreGraphics

/// One recorded clipboard payload. Text carries its string inline; images are
/// stored as PNG files referenced by name, with pixel size for the row label.
///
/// `isPinned` entries sit at the top of the list and are exempt from the FIFO
/// trim — the "keep my one SQL snippet forever" case. Decoding is hand-written
/// so an `index.json` written before pinning existed still loads.
struct ClipboardEntry: Codable, Identifiable, Equatable {
    enum Kind: Codable, Equatable {
        case text(String)
        case image(file: String, width: Int, height: Int)
        /// A Finder-style file copy. Paths + metadata ONLY — nothing is copied
        /// into the store, so a 20 GB copy costs a few hundred bytes of index.
        case files([ClipboardFileRecord])
    }

    let id: UUID
    let date: Date
    let kind: Kind
    var isPinned: Bool

    init(id: UUID, date: Date, kind: Kind, isPinned: Bool = false) {
        self.id = id
        self.date = date
        self.kind = kind
        self.isPinned = isPinned
    }

    private enum CodingKeys: String, CodingKey {
        case id, date, kind, isPinned
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        date = try container.decode(Date.self, forKey: .date)
        kind = try container.decode(Kind.self, forKey: .kind)
        // Absent in indexes written before pinning — defaults to unpinned.
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    }
}

final class ClipboardHistoryService {
    static let shared = ClipboardHistoryService()

    static let entryLimit = 500

    /// Newest first. Read directly by the panel when it opens.
    private(set) var entries: [ClipboardEntry] = []

    private var pollTimer: Timer?
    /// The changeCount as last seen by us — either via polling or via our own
    /// writes (`noteOwnWrite`), which must never be recorded.
    private var lastSeenCount: Int
    /// Depth of in-flight PASSIVE text captures (selection-bar drag watching).
    /// Those synthesize ⌘C and put the pasteboard back afterwards; neither the
    /// transient payload nor its restore is a real user copy, so nothing is
    /// recorded while the window is open.
    private var transientDepth = 0
    /// Hard stop for a capture that never reports back — a stuck depth would
    /// mute the recorder for the rest of the session.
    private var transientDeadline: Date?

    private let directory: URL
    private let indexURL: URL
    /// Serial queue for PNG writes + index persistence (keeps file order and
    /// keeps main-thread work to the cheap decode/encode).
    private let ioQueue = DispatchQueue(label: "com.aigens.jj-type.clipboard.io", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private static let saveDelay: TimeInterval = 0.3

    /// Row thumbnails, keyed by file URL (a full-size decode per keystroke
    /// would be absurd; the cache holds the last references alive).
    private let thumbnailCache = NSCache<NSURL, NSImage>()

    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// Marks a payload the history must never archive. `record` already drops
    /// anything carrying this type, so a writer that puts a SECRET on the
    /// pasteboard (an unredacted API export) can keep it out of `index.json`
    /// without opening a transient capture window.
    static func markSensitive(_ pasteboard: NSPasteboard) {
        pasteboard.setData(Data(), forType: transientType)
    }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        directory = support.appendingPathComponent("JJType/ClipboardHistory", isDirectory: true)
        indexURL = directory.appendingPathComponent("index.json")
        lastSeenCount = NSPasteboard.general.changeCount
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        loadIndex()
        reconcileOrphanImages()
    }

    /// Starts the poller. Called once from applicationDidFinishLaunching.
    func start() {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) {
            [weak self] _ in self?.poll()
        }
    }

    // MARK: - Recording

    @objc private func poll() {
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard count != lastSeenCount else { return }
        // Passive selection capture (synthetic ⌘C + restore): skip entirely —
        // and do NOT advance the baseline: endTransientCapture(recordCurrent:)
        // depends on the stale count to pick up a FOREIGN copy made inside
        // the window (advancing it here swallowed that copy for good).
        guard !isRecordingSuppressed() else { return }
        lastSeenCount = count
        record(pasteboard)
    }

    // MARK: - Transient windows

    /// Brackets a passive capture (TextCaptureService's `restore` policy).
    /// While any window is open the poller re-baselines the changeCount
    /// without recording, so a mere drag selection never lands in the history.
    func beginTransientCapture() {
        transientDepth += 1
        transientDeadline = Date().addingTimeInterval(3)
    }

    /// Closing the last window re-baselines again: the restore write itself is
    /// ours and must not be recorded either. `recordCurrent` is for the case
    /// where a FOREIGN write landed inside the window (the user's own ⌘C) —
    /// that is a real copy, so it is left for the next poll instead of being
    /// swallowed by the re-baseline.
    func endTransientCapture(recordCurrent: Bool = false) {
        transientDepth = max(0, transientDepth - 1)
        guard transientDepth == 0 else { return }
        transientDeadline = nil
        guard !recordCurrent else { return }
        noteOwnWrite()
    }

    private func isRecordingSuppressed() -> Bool {
        guard transientDepth > 0 else { return false }
        if let transientDeadline, Date() > transientDeadline {
            transientDepth = 0
            self.transientDeadline = nil
            return false
        }
        return true
    }

    private func record(_ pasteboard: NSPasteboard) {
        let types = pasteboard.types ?? []

        // Password managers (and polite writers) mark sensitive / ephemeral
        // payloads — never record those.
        if types.contains(Self.concealedType) || types.contains(Self.transientType) { return }
        // File copies FIRST: Finder writes a path string next to the file list,
        // so the text branch would otherwise record "/Users/me/a.pdf" as text.
        if let urls = ClipboardFileCapture.fileURLs(in: pasteboard, types: types) {
            guard ClipboardHistoryPrefs.recordsFiles else { return }
            let paths = urls.map(\.path)
            // Re-copying the same selection is a no-op, not a new row.
            let newestPaths = entries.lazy.compactMap { entry -> [String]? in
                if case .files(let records) = entry.kind { return records.map(\.path) }
                return nil
            }.first
            if newestPaths == paths { return }
            let entry = ClipboardEntry(id: UUID(),
                                       date: Date(),
                                       kind: .files(urls.map { ClipboardFileRecord(url: $0) }))
            insert(entry)
            resolveFileMetadata(for: entry.id, urls: urls)
            return
        }

        if let text = pasteboard.string(forType: .string) {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            // Re-copying the identical content is a no-op, not a duplicate
            // row. Compared against the newest TEXT entry, not `entries.first`
            // — a later image copy used to hide the duplicate behind it.
            let newestText = entries.lazy.compactMap { entry -> String? in
                if case .text(let value) = entry.kind { return value }
                return nil
            }.first
            if newestText == text { return }
            insert(ClipboardEntry(id: UUID(), date: Date(), kind: .text(text)))
            return
        }

        if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            let fileName = "\(UUID().uuidString).png"
            let fileURL = directory.appendingPathComponent(fileName)
            // Dimensions first (cheap metadata read on the main thread); the
            // PNG normalization + file write run on the IO queue — only the
            // Sendable `data` crosses the boundary. A write failure rolls the
            // entry back out on the main actor.
            guard let rep = NSBitmapImageRep(data: data),
                  rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return }
            let entry = ClipboardEntry(id: UUID(), date: Date(),
                                       kind: .image(file: fileName,
                                                    width: rep.pixelsWide,
                                                    height: rep.pixelsHigh),
                                       isPinned: false)
            insert(entry)
            ioQueue.async { [weak self, data, fileURL, entryId = entry.id] in
                let payload = NSBitmapImageRep(data: data)?
                    .representation(using: .png, properties: [:]) ?? data
                do {
                    try payload.write(to: fileURL)
                } catch {
                    NSLog("[JJType] clipboard image write failed: %@",
                          error.localizedDescription)
                    DispatchQueue.main.async {
                        self?.entries.removeAll { $0.id == entryId }
                        self?.scheduleSave()
                    }
                }
            }
        }
    }

    private func insert(_ entry: ClipboardEntry) {
        entries.insert(entry, at: 0)
        trimToLimit()
        scheduleSave()
    }

    /// Sizes / directory flags land after the fact: walking a big folder can take
    /// seconds and the poller runs on the main run loop while the user is typing,
    /// so the row first appears with names only and is refined off-main.
    private func resolveFileMetadata(for id: UUID, urls: [URL]) {
        let deadline = Date().addingTimeInterval(2.5)
        Task.detached(priority: .utility) { [weak self] in
            let metadata = ClipboardFileCapture.metadata(for: urls, deadline: deadline)
            let owner = self
            Task { @MainActor in owner?.applyFileMetadata(metadata, for: id) }
        }
    }

    private func applyFileMetadata(_ metadata: [String: ClipboardFileCapture.Metadata],
                                   for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }),
              case .files(var records) = entries[index].kind else { return }
        var changed = false
        for slot in records.indices {
            guard let info = metadata[records[slot].path] else { continue }
            if records[slot].isDirectory != info.isDirectory || records[slot].size != info.size {
                records[slot].isDirectory = info.isDirectory
                records[slot].size = info.size
                changed = true
            }
        }
        guard changed else { return }
        let old = entries[index]
        entries[index] = ClipboardEntry(id: old.id, date: old.date,
                                        kind: .files(records), isPinned: old.isPinned)
        scheduleSave()
    }

    /// FIFO trim over the UNPINNED entries only: pinned rows are the user's
    /// explicit keep list and never fall out of the history. Removing a pinned
    /// row from the middle would also shuffle the visible order, so the trimmed
    /// array keeps its original sequence.
    private func trimToLimit() {
        guard entries.count > Self.entryLimit else { return }
        var kept: [ClipboardEntry] = []
        kept.reserveCapacity(entries.count)
        var unpinnedCount = 0
        var removed: [ClipboardEntry] = []
        for entry in entries {
            if entry.isPinned {
                kept.append(entry)
            } else if unpinnedCount < Self.entryLimit {
                kept.append(entry)
                unpinnedCount += 1
            } else {
                removed.append(entry)
            }
        }
        guard !removed.isEmpty else { return }
        entries = kept
        deleteImageFiles(of: removed)
    }

    // MARK: - Pinning

    /// ⌘P in the panel: pinned entries sort above the chronological list and
    /// survive the FIFO trim.
    func togglePin(_ entry: ClipboardEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].isPinned.toggle()
        scheduleSave()
    }

    // MARK: - Read helpers (panel rows)

    func text(for entry: ClipboardEntry) -> String? {
        guard case .text(let text) = entry.kind else { return nil }
        return text
    }

    func thumbnail(for entry: ClipboardEntry) -> NSImage? {
        guard case .image(let file, _, _) = entry.kind else { return nil }
        let url = directory.appendingPathComponent(file)
        if let cached = thumbnailCache.object(forKey: url as NSURL) { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        thumbnailCache.setObject(image, forKey: url as NSURL)
        return image
    }

    /// Full-size image of an image entry — the OCR source. Read off the main
    /// thread by the caller (a 5K screenshot decodes slowly).
    func imageData(for entry: ClipboardEntry) -> Data? {
        guard case .image(let file, _, _) = entry.kind else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent(file))
    }

    /// File records of a file entry (empty for the other kinds).
    func files(for entry: ClipboardEntry) -> [ClipboardFileRecord] {
        guard case .files(let records) = entry.kind else { return [] }
        return records
    }

    /// The kind filter this entry satisfies — one place so the panel's list,
    /// its ⌥F chip and its export all agree.
    func matches(_ entry: ClipboardEntry, filter: ClipboardKindFilter) -> Bool {
        switch filter {
        case .all: return true
        case .text:
            if case .text = entry.kind { return true }
            return false
        case .image:
            if case .image = entry.kind { return true }
            return false
        case .file:
            if case .files = entry.kind { return true }
            return false
        }
    }

    /// Pinned rows first (in their original chronological order), then the
    /// rest — the single ordering the panel renders and the reason a pinned
    /// row never scrolls away.
    var displayEntries: [ClipboardEntry] {
        entries.filter(\.isPinned) + entries.filter { !$0.isPinned }
    }

    // MARK: - Write back

    /// ⏎ in the panel: put the entry on the pasteboard, then synthesize ⌘V
    /// into the app that was frontmost when the panel opened. Without the
    /// Accessibility grant it degrades to copy-only with a toast.
    func paste(entry: ClipboardEntry, previousApp: NSRunningApplication?) {
        guard writeToPasteboard(entry) else {
            CaptureToast.shared.show("图片文件已不存在，未复制", symbol: "exclamationmark.triangle")
            return
        }
        guard AccessibilityPermission.isGranted else {
            CaptureToast.shared.show("已复制（缺少辅助功能权限，无法自动粘贴）",
                                     symbol: "doc.on.doc")
            return
        }
        // One beat for the panel to finish closing before the synthetic ⌘V,
        // so the keystroke cannot land on the outgoing HUD.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            // Our panel never activates the app, so the original target usually
            // still has focus; the activation dance is only the safety net for
            // the (rare) case where the panel's fallback activation kicked in.
            if let previousApp,
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                   != previousApp.bundleIdentifier {
                previousApp.activate()
                let deadline = Date().addingTimeInterval(0.4)
                while Date() < deadline,
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                          != previousApp.bundleIdentifier {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
            }
            Self.postCommandV()
        }
    }

    /// ⌘⏎ in the panel: copy without pasting. `false` = nothing landed on the
    /// pasteboard, so the caller must not report 已复制.
    @discardableResult
    func copyOnly(_ entry: ClipboardEntry) -> Bool {
        writeToPasteboard(entry)
    }

    /// Plain-text paste of one history entry: writes ONLY the .string type
    /// (dropping RTF/HTML/images), synthesizes ⌘V into the previous app, then
    /// restores the original pasteboard so the rich copy is not lost.
    func pastePlainText(entry: ClipboardEntry, previousApp: NSRunningApplication?) {
        guard case .text(let text) = entry.kind else { return }
        let pasteboard = NSPasteboard.general
        let saved = snapshotPasteboard(pasteboard)
        let changeCount = writePlainTextToPasteboard(text)
        deliverCommandV(previousApp: previousApp,
                        restoring: saved,
                        ifChangeCount: changeCount)
    }

    /// Global hotkey: strip formatting from whatever is on the pasteboard and
    /// paste the plain text into the frontmost app. Returns false when there
    /// is no text to paste.
    @discardableResult
    func pasteCurrentClipboardAsPlainText() -> Bool {
        let pasteboard = NSPasteboard.general
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return false }
        let saved = snapshotPasteboard(pasteboard)
        let changeCount = writePlainTextToPasteboard(text)
        guard AccessibilityPermission.isGranted else {
            CaptureToast.shared.show("已转为纯文本复制（缺少辅助功能权限，无法自动粘贴）",
                                     symbol: "doc.plaintext")
            return true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            Self.postCommandV()
            self?.restorePasteboardIfUnchanged(saved, changeCount: changeCount, after: 0.45)
        }
        return true
    }

    @discardableResult
    private func writePlainTextToPasteboard(_ text: String) -> Int {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setData(Data(), forType: Self.transientType)
        noteOwnWrite()
        return pasteboard.changeCount
    }

    /// Copies every type of every item before `clearContents()` invalidates
    /// them, so a plain-text paste can put the original rich content back.
    private func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { source in
            let copy = NSPasteboardItem()
            for type in source.types {
                if let data = source.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
    }

    /// Restores the snapshot only when nothing else replaced the pasteboard
    /// in the meantime, so we never clobber a new user copy.
    private func restorePasteboardIfUnchanged(_ items: [NSPasteboardItem],
                                              changeCount: Int,
                                              after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            let pasteboard = NSPasteboard.general
            guard pasteboard.changeCount == changeCount, !items.isEmpty else { return }
            pasteboard.clearContents()
            pasteboard.writeObjects(items)
            self?.noteOwnWrite()
        }
    }

    private func deliverCommandV(previousApp: NSRunningApplication?,
                                 restoring items: [NSPasteboardItem]? = nil,
                                 ifChangeCount expected: Int = -1) {
        guard AccessibilityPermission.isGranted else {
            CaptureToast.shared.show("已复制为纯文本（缺少辅助功能权限，无法自动粘贴）",
                                     symbol: "doc.plaintext")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            if let previousApp,
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                   != previousApp.bundleIdentifier {
                previousApp.activate()
                let deadline = Date().addingTimeInterval(0.4)
                while Date() < deadline,
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                          != previousApp.bundleIdentifier {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
            }
            Self.postCommandV()
            if let items {
                self?.restorePasteboardIfUnchanged(items, changeCount: expected, after: 0.45)
            }
        }
    }

    /// Panel ⇧⌘E: the history as one JSON document. File entries export as paths
    /// + metadata (never payload bytes); `copyFilesInto` additionally duplicates
    /// the referenced files next to the JSON, off the main thread, because a
    /// selection can be gigabytes.
    func export(entries: [ClipboardEntry],
                to url: URL,
                copyFilesInto directoryURL: URL? = nil,
                completion: ((Result<Int, Error>) -> Void)? = nil) {
        let formatter = ISO8601DateFormatter()
        let items: [[String: Any]] = entries.map { entry in
            var base: [String: Any] = ["id": entry.id.uuidString,
                                       "date": formatter.string(from: entry.date),
                                       "pinned": entry.isPinned]
            switch entry.kind {
            case .text(let text):
                base["kind"] = "text"
                base["text"] = text
            case .image(let file, let width, let height):
                base["kind"] = "image"
                base["storedFile"] = file
                base["width"] = width
                base["height"] = height
            case .files(let records):
                base["kind"] = "file"
                base["files"] = records.map { record -> [String: Any] in
                    var item: [String: Any] = ["name": record.displayName,
                                               "path": record.path,
                                               "isDirectory": record.isDirectory,
                                               "exists": FileManager.default
                                                   .fileExists(atPath: record.path)]
                    if let size = record.size { item["size"] = size }
                    return item
                }
            }
            return base
        }
        let document: [String: Any] = ["app": "JJType",
                                       "exportedAt": formatter.string(from: Date()),
                                       "count": items.count,
                                       "items": items]
        let payload = Self.ioSafeJSON(document)
        let copies = entries.flatMap { entry -> [ClipboardFileRecord] in
            guard case .files(let records) = entry.kind else { return [] }
            return records
        }
        ioQueue.async {
            do {
                try payload.write(to: url, options: .atomic)
            } catch {
                DispatchQueue.main.async { completion?(.failure(error)) }
                return
            }
            var copied = 0
            if let directoryURL, !copies.isEmpty {
                try? FileManager.default.createDirectory(at: directoryURL,
                                                        withIntermediateDirectories: true)
                for record in copies {
                    let source = record.url.standardizedFileURL
                    guard FileManager.default.fileExists(atPath: source.path) else { continue }
                    let destinationRoot = directoryURL.standardizedFileURL
                    let sourcePath = source.path
                    let destinationPath = destinationRoot.path
                    // Never copy a source into itself or a folder into its own descendant,
                    // and skip sources already inside the export destination.
                    if sourcePath == destinationPath
                        || destinationPath.hasPrefix(sourcePath + "/")
                        || sourcePath.hasPrefix(destinationPath + "/") {
                        continue
                    }
                    // Preserve duplicate basenames from different folders by allocating a
                    // free name instead of silently failing the second copyItem.
                    let base = source.deletingPathExtension().lastPathComponent
                    let ext = source.pathExtension
                    var candidate = destinationRoot.appendingPathComponent(source.lastPathComponent)
                    var suffix = 2
                    while FileManager.default.fileExists(atPath: candidate.path) {
                        let name = ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)"
                        candidate = destinationRoot.appendingPathComponent(name)
                        suffix += 1
                    }
                    if (try? FileManager.default.copyItem(at: source, to: candidate)) != nil {
                        copied += 1
                    }
                }
            }
            DispatchQueue.main.async { completion?(.success(copied)) }
        }
    }

    /// Pretty JSON without a Codable round-trip (the document shape is a mix of
    /// per-kind keys, so a hand-built dictionary is the honest representation).
    private static func ioSafeJSON(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object,
                                     options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    /// ⌥-click / context menu: reveal a file entry's paths in Finder.
    func reveal(entry: ClipboardEntry) {
        let urls = files(for: entry).map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// Writes an image entry's PNG to disk (panel ⌘S / context menu).
    func saveImage(entry: ClipboardEntry, to url: URL) throws {
        guard let data = imageData(for: entry) else {
            throw NSError(domain: "JJType.Clipboard", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "图片数据已不存在"])
        }
        try data.write(to: url, options: .atomic)
    }

    /// Puts the entry on the general pasteboard. `false` means nothing was written,
    /// which happens only for an image whose PNG no longer exists: the payload is
    /// resolved BEFORE `clearContents()`, because the old order wiped whatever the
    /// user had copied last and then silently failed to write the image back.
    @discardableResult
    private func writeToPasteboard(_ entry: ClipboardEntry) -> Bool {
        var png: Data?
        if case .image = entry.kind {
            guard let data = imageData(for: entry) else { return false }
            png = data
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        switch entry.kind {
        case .text(let text):
            pasteboard.setString(text, forType: .string)
        case .image:
            if let png { pasteboard.setData(png, forType: .png) }
        case .files(let records):
            // Real file-URL items (plus the legacy file list on the first one):
            // ⌘V into Finder then works, which a path string never would.
            let urls = records.map(\.url)
            let items = ClipboardFileCapture.pasteboardItems(for: urls,
                                                             markerType: Self.transientType)
            if items.isEmpty {
                // A record list that went empty still must not leave the
                // pasteboard cleared and useless.
                pasteboard.setString(records.map(\.path).joined(separator: "\n"), forType: .string)
            } else {
                pasteboard.writeObjects(items)
            }
        }
        // Polite marker: our own write-back is ephemeral and must not pollute
        // other clipboard managers' histories either.
        pasteboard.setData(Data(), forType: Self.transientType)
        noteOwnWrite()
        return true
    }

    /// Snapshots the changeCount after our own pasteboard writes so the poller
    /// never records them.
    private func noteOwnWrite() {
        lastSeenCount = NSPasteboard.general.changeCount
    }

    /// Synthesizes ⌘V to the session tap (Accessibility only) — same pattern
    /// as TextCaptureService's ⌘C.
    private static func postCommandV() {
        let keyCodeV: CGKeyCode = 9 // kVK_ANSI_V
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: false)
        keyDown?.flags = CGEventFlags.maskCommand
        keyUp?.flags = CGEventFlags.maskCommand
        keyDown?.post(tap: .cgSessionEventTap)
        keyUp?.post(tap: .cgSessionEventTap)
    }

    // MARK: - Management

    /// ⌥⌫ in the panel (utils-8): removes one entry, persists, and deletes
    /// its image file (if any) off the main thread.
    func remove(_ entry: ClipboardEntry) {
        let before = entries.count
        entries.removeAll { $0.id == entry.id }
        guard entries.count != before else { return }
        if case .image(let file, _, _) = entry.kind {
            thumbnailCache.removeObject(forKey: directory.appendingPathComponent(file) as NSURL)
        }
        scheduleSave()
        deleteImageFiles(of: [entry])
    }

    /// Panel ⇧⌘⌫: removes every UNPINNED entry (pinned rows stay); their image
    /// files are deleted off the main thread.
    func clearUnpinned() {
        let removed = entries.filter { !$0.isPinned }
        guard !removed.isEmpty else { return }
        entries.removeAll { !$0.isPinned }
        for entry in removed {
            if case .image(let file, _, _) = entry.kind {
                thumbnailCache.removeObject(forKey: directory.appendingPathComponent(file) as NSURL)
            }
        }
        scheduleSave()
        deleteImageFiles(of: removed)
    }

    /// Settings → 工具 → 清空. Removes every entry and every stored image.
    func clearAll() {
        entries.removeAll()
        thumbnailCache.removeAllObjects()
        scheduleSave(immediate: true)
        ioQueue.async { [directory] in
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
            for url in files where url.pathExtension.lowercased() == "png" {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Persistence

    private func scheduleSave(immediate: Bool = false) {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.performSave() }
        pendingSave = work
        if immediate {
            performSaveNowVia(work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
        }
    }

    /// The `immediate` path still goes through the work item so a pending coalesced
    /// save is cancelled by the same mechanism.
    private func performSaveNowVia(_ work: DispatchWorkItem) {
        work.perform()
    }

    /// Quit hook. The coalesced write is normally dispatched and forgotten, so a copy
    /// made a moment before termination could be lost with the process — draining the
    /// IO queue with a bounded wait is correct here because there is no UI left to
    /// keep responsive. Never `ioQueue.sync`: a stalled disk would hang the teardown.
    func flushPendingWrites() {
        scheduleSave(immediate: true)
        let drained = DispatchSemaphore(value: 0)
        ioQueue.async { drained.signal() }
        if drained.wait(timeout: .now() + 2) == .timedOut {
            NSLog("[JJType] clipboard flush timed out — the newest copy may not be on disk")
        }
    }

    private func performSave() {
        pendingSave = nil
        let snapshot = entries
        let url = indexURL
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([ClipboardEntry].self, from: data) else {
            return
        }
        // Drop entries whose image file vanished (manual cleanup, disk issue).
        entries = decoded.filter { entry in
            guard case .image(let file, _, _) = entry.kind else { return true }
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path)
        }
    }

    /// Deletes image files no longer referenced by the index (crash mid-trim,
    /// failed writes) and entries' files removed by trimming.
    private func deleteImageFiles(of removed: [ClipboardEntry]) {
        guard !removed.isEmpty else { return }
        ioQueue.async { [directory] in
            for entry in removed {
                guard case .image(let file, _, _) = entry.kind else { continue }
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
            }
        }
    }

    private func reconcileOrphanImages() {
        let referenced = Set(entries.compactMap { entry -> String? in
            guard case .image(let file, _, _) = entry.kind else { return nil }
            return file
        })
        let dir = directory
        ioQueue.async {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in files
            where url.pathExtension.lowercased() == "png" && !referenced.contains(url.lastPathComponent) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
