//
//  DownloadManager.swift
//  jj-type
//
//  MainActor owner of the download task list: persisted records (`tasks.json`),
//  one engine per task and a 1 s tick that refreshes snapshots (speed /
//  progress) and writes the task list only when a record actually changed.
//

import Foundation

nonisolated enum DownloadCompletionAction: String, CaseIterable, Sendable {
    case none
    case sleep
    case shutdown

    var title: String {
        switch self {
        case .none: return "不执行操作"
        case .sleep: return "睡眠"
        case .shutdown: return "关机"
        }
    }
}

nonisolated enum DownloadSettings {
    static let directoryKey = "jjtype.downloader.directory"
    static let connectionsKey = "jjtype.downloader.connections"
    static let speedLimitKey = "jjtype.downloader.speedLimitKBps"
    static let maxActiveKey = "jjtype.downloader.maxActiveTasks"
    static let notifyOnCompleteKey = "jjtype.downloader.notifyOnComplete"
    static let completionActionKey = "jjtype.downloader.completionAction"

    static var directory: URL {
        if let path = UserDefaults.standard.string(forKey: directoryKey), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads", isDirectory: true)
    }

    static var connections: Int {
        let stored = UserDefaults.standard.integer(forKey: connectionsKey)
        guard stored >= 1 else { return 4 }
        return min(stored, 8)
    }

    /// 0 = unlimited. Stored in KB/s so the settings popup holds friendly values.
    static var speedLimitBytesPerSecond: Int64 {
        let kb = UserDefaults.standard.integer(forKey: speedLimitKey)
        return kb > 0 ? Int64(kb) * 1024 : 0
    }

    static var maxActiveTasks: Int {
        let stored = UserDefaults.standard.integer(forKey: maxActiveKey)
        guard stored >= 1 else { return 2 }
        return min(stored, 5)
    }

    /// Completion notifications default ON; the system prompt appears on the
    /// first completed download (or when the settings checkbox is switched on).
    static var notifyOnComplete: Bool {
        if UserDefaults.standard.object(forKey: notifyOnCompleteKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: notifyOnCompleteKey)
    }

    static var completionAction: DownloadCompletionAction {
        guard let raw = UserDefaults.standard.string(forKey: completionActionKey),
              let action = DownloadCompletionAction(rawValue: raw) else { return .none }
        return action
    }
}

/// Extracts every http/https URL from a pasted or dropped text blob (one link
/// per line, or separated by spaces / commas).
nonisolated enum DownloadBatchParser {
    static func extractURLs(from text: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ",，;；"))
        var seen = Set<String>()
        var result: [String] = []
        for token in text.components(separatedBy: separators) {
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"\'()[]{}"))
            guard !trimmed.isEmpty else { continue }
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}

@MainActor
final class DownloadTaskStore {
    private let fileURL: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let directory = base.appendingPathComponent("JJType/Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("tasks.json")
    }

    func load() -> [DownloadRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([DownloadRecord].self, from: data)) ?? []
    }

    func save(_ records: [DownloadRecord]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

@MainActor
final class DownloadManager {
    static let shared = DownloadManager()

    private(set) var records: [DownloadRecord]
    private(set) var snapshots: [UUID: DownloadSnapshot] = [:]
    /// Completed tasks whose final file no longer exists on disk.
    private(set) var missingCompletedFiles: Set<UUID> = []
    /// Called after every tick that produced new snapshot or record data.
    var onUpdate: (() -> Void)?

    private let store = DownloadTaskStore()
    private var engines: [UUID: DownloadEngine] = [:]
    private var tickTask: Task<Void, Never>?

    private init() {
        DownloadRateLimiter.shared.setBytesPerSecond(DownloadSettings.speedLimitBytesPerSecond)
        records = store.load()
        var repaired = false
        // A record that was running when the app died can never still be
        // running now; surface it as paused so 继续 revalidates the part file.
        // A record stuck in `verifying` (killed mid-save) is unrecoverable
        // as-is and becomes paused too. Queued records stay queued and are
        // restarted by pumpQueue() below.
        for index in records.indices {
            switch records[index].state {
            case .probing, .running, .verifying:
                records[index].state = .paused
                repaired = true
            default:
                break
            }
        }
        if repaired {
            store.save(records)
        }
        checkCompletedFiles()
        if !records.isEmpty {
            ensureTicker()
            // Queued tasks (added while the concurrent cap was full, or left
            // queued by an app quit) must not sit forever after relaunch.
            pumpQueue()
        }
    }

    // MARK: - Commands

    @discardableResult
    func start(urlString: String) throws -> UUID {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw DownloadError.invalidURL
        }
        // Same link already tracked: adding it again would create a second
        // independent task and both would fight over the same server slot.
        if let existing = records.first(where: { $0.urlString == trimmed }) {
            if existing.state == .completed {
                if missingCompletedFiles.contains(existing.id) {
                    throw DownloadError.duplicate(
                        "该链接已下载完成，但文件已被删除；请在「已完成」中点击重新下载")
                }
                throw DownloadError.duplicate("该链接已下载完成：\(existing.fileName)")
            }
            throw DownloadError.duplicate("该链接已在下载列表中")
        }

        let directory = DownloadSettings.directory
        let record = DownloadRecord(id: UUID(),
                                    urlString: trimmed,
                                    fileName: "",
                                    directoryPath: directory.path,
                                    totalBytes: 0,
                                    downloadedBytes: 0,
                                    connections: DownloadSettings.connections,
                                    pieceSize: 0,
                                    pieceCount: 0,
                                    completedPieces: 0,
                                    state: .queued,
                                    errorText: nil,
                                    createdAt: Date())
        records.append(record)
        store.save(records)
        pumpQueue()
        onUpdate?()
        return record.id
    }

    /// User asked to continue: re-queue and let the pump respect the
    /// concurrent-task cap.
    func resume(id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        guard records[index].state == .paused || records[index].state == .failed else { return }
        records[index].state = .queued
        records[index].errorText = nil
        // The old snapshot still says paused/failed; without dropping it the
        // row keeps showing that state while the task waits for a free slot.
        snapshots[id] = nil
        store.save(records)
        pumpQueue()
        onUpdate?()
    }

    func pause(id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        if let engine = engines[id] {
            Task { await engine.pause(); await self.refresh() }
        } else {
            // Still queued — no engine exists yet, just take it out of the queue.
            records[index].state = .paused
            store.save(records)
            onUpdate?()
            pumpQueue()
        }
    }

    /// Re-queues a completed task whose file was removed from disk. The old
    /// record fields are reset so the fresh probe cannot inherit stale sizes.
    func restart(id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }),
              records[index].state == .completed else { return }
        engines.removeValue(forKey: id)
        records[index].state = .queued
        records[index].totalBytes = 0
        records[index].downloadedBytes = 0
        records[index].pieceSize = 0
        records[index].pieceCount = 0
        records[index].completedPieces = 0
        records[index].errorText = nil
        // Re-downloading counts as a fresh task: it moves to the top of the
        // list instead of keeping the original (old) position.
        records[index].createdAt = Date()
        missingCompletedFiles.remove(id)
        // Drop the finished engine's snapshot too: the row prefers snapshot
        // state over record state, and a stale `.completed` one would keep
        // showing 已完成 (or 文件已删除) while the task re-queues.
        snapshots[id] = nil
        store.save(records)
        pumpQueue()
        onUpdate?()
    }

    /// `removeCompletedFile` is only meaningful for completed tasks; unfinished
    /// ones always drop their temp files. The final file is removed here (not
    /// in the engine) because a completed task restored after a relaunch has
    /// no engine at all.
    func cancelAndRemove(id: UUID, removeCompletedFile: Bool = false) {
        cancelAndRemove(ids: [id], removeCompletedFile: removeCompletedFile)
    }

    func cancelAndRemove(ids: [UUID], removeCompletedFile: Bool = false) {
        let idSet = Set(ids)
        if removeCompletedFile {
            for record in records where idSet.contains(record.id)
                && record.state == .completed
                && !record.fileName.isEmpty {
                let file = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
                    .appendingPathComponent(record.fileName)
                try? FileManager.default.removeItem(at: file)
            }
        }
        for id in ids {
            if let engine = engines.removeValue(forKey: id) {
                Task { await engine.deleteFiles(); await self.refresh() }
            } else if let record = records.first(where: { $0.id == id }),
                      record.state != .completed {
                // A task restored from tasks.json after a relaunch has no
                // engine, so nobody else would ever remove its UUID-named
                // `.part` / `.jjdl` temp files.
                let directory = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
                let stem = id.uuidString
                try? FileManager.default.removeItem(
                    at: directory.appendingPathComponent("\(stem).part"))
                try? FileManager.default.removeItem(
                    at: directory.appendingPathComponent("\(stem).jjdl"))
            }
            snapshots[id] = nil
            missingCompletedFiles.remove(id)
        }
        records.removeAll { idSet.contains($0.id) }
        store.save(records)
        onUpdate?()
        pumpQueue()
    }

    /// Settings page hook: apply the global rate cap and re-evaluate the queue
    /// (the concurrent-task cap may have been raised).
    func applySettings() {
        DownloadRateLimiter.shared.setBytesPerSecond(DownloadSettings.speedLimitBytesPerSecond)
        pumpQueue()
    }

    /// Starts queued tasks while the concurrent-task cap allows. Records are
    /// flipped to `.probing` synchronously so a second pump can never start the
    /// same task twice before the engine's first refresh lands.
    private func pumpQueue() {
        let limit = DownloadSettings.maxActiveTasks
        var active = records.reduce(0) { partial, record in
            switch record.state {
            case .running, .probing, .verifying: return partial + 1
            default: return partial
            }
        }
        guard active < limit else { return }

        var started = false
        for index in records.indices where records[index].state == .queued {
            if active >= limit { break }
            records[index].state = .probing
            records[index].connections = DownloadSettings.connections
            // The persisted record is flipped first so a concurrent pump skips
            // it, but the engine itself must start from a startable state: it
            // inherits the record's state in init, and start() bails out on
            // `.probing` (the double-start guard).
            var startingRecord = records[index]
            startingRecord.state = .queued
            let engine = engineIfNeeded(startingRecord)
            active += 1
            started = true
            Task { await engine.start(); await self.refresh() }
        }
        if started {
            store.save(records)
        }
    }

    // MARK: - Refresh

    /// Re-stat every completed task's file so the list can flag files the user
    /// removed in Finder. Runs on the 1 s tick (also with no engines alive).
    @discardableResult
    private func checkCompletedFiles() -> Bool {
        var missing: Set<UUID> = []
        for record in records where record.state == .completed && !record.fileName.isEmpty {
            let file = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
                .appendingPathComponent(record.fileName)
            if !FileManager.default.fileExists(atPath: file.path) {
                missing.insert(record.id)
            }
        }
        guard missing != missingCompletedFiles else { return false }
        missingCompletedFiles = missing
        return true
    }

    /// Immediate check for the window: a file removed while the window was
    /// closed must be flagged the moment it opens, not one tick later.
    func checkFilesNow() {
        if checkCompletedFiles() {
            onUpdate?()
        }
    }

    func refresh() async {
        let filesChanged = checkCompletedFiles()
        guard !engines.isEmpty else {
            if filesChanged { onUpdate?() }
            return
        }
        var recordChanged = false
        var snapshotChanged = false

        var newlyCompleted: [DownloadRecord] = []
        for (id, engine) in Array(engines) {
            let snapshot = await engine.snapshot()
            let record = await engine.currentRecord()
            // The user may have deleted OR restarted the task while we awaited
            // the engine. Comparing identity (not just presence) matters:
            // restart() swaps in a fresh engine under the same id, and this
            // old engine's completed snapshot must not overwrite the reset
            // record.
            guard let current = engines[id], current === engine else { continue }
            if snapshots[id] != snapshot {
                snapshots[id] = snapshot
                snapshotChanged = true
            }
            if let index = records.firstIndex(where: { $0.id == id }),
               records[index] != record {
                let previous = records[index].state
                records[index] = record
                if previous != .completed && record.state == .completed {
                    newlyCompleted.append(record)
                }
                recordChanged = true
            }
        }

        if recordChanged {
            store.save(records)
        }
        if recordChanged {
            // A slot may have freed (completed / failed / paused task).
            pumpQueue()
        }
        if !newlyCompleted.isEmpty {
            for record in newlyCompleted {
                DownloadNotifier.shared.notifyCompleted(record)
            }
            // Only after the whole batch settled: a queued task was just
            // pumped above, and paused/failed tasks still count as unfinished.
            let hasUnfinished = records.contains { record in
                switch record.state {
                case .queued, .probing, .running, .verifying, .paused, .failed:
                    return true
                case .completed:
                    return false
                }
            }
            if !hasUnfinished {
                DownloadNotifier.shared.handleAllFinished()
            }
        }
        if recordChanged || snapshotChanged || filesChanged {
            onUpdate?()
        }
    }

    private func engineIfNeeded(_ record: DownloadRecord) -> DownloadEngine {
        if let engine = engines[record.id] {
            return engine
        }
        let engine = DownloadEngine(record: record)
        engines[record.id] = engine
        ensureTicker()
        return engine
    }

    private func ensureTicker() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                await self.refresh()
            }
        }
    }
}
