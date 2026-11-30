//
//  TranslationHistory.swift
//  jj-type
//
//  Local translation history (input / output / provider / date) with
//  favourites. Persisted to Application Support as one JSON index; writes are
//  coalesced onto a serial IO queue so a burst of translations never blocks
//  the main thread.
//
//  Capacity: 200 non-favourite records. Favourites are exempt from trimming —
//  the user pinned them on purpose.
//

import Foundation

nonisolated struct TranslationRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let input: String
    let output: String
    let provider: String
    var isFavorite: Bool
}

final class TranslationHistoryStore {
    static let shared = TranslationHistoryStore()

    /// Non-favourite records kept; favourites are never trimmed.
    static let limit = 200

    /// Newest first.
    private(set) var records: [TranslationRecord] = []

    /// Fired on the main actor after every mutation (panel refresh).
    var onChange: (() -> Void)?

    private let directory: URL
    private let indexURL: URL
    private let ioQueue = DispatchQueue(label: "com.aigens.jj-type.translation-history.io",
                                        qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private static let saveDelay: TimeInterval = 0.3

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        directory = support.appendingPathComponent("JJType/TranslationHistory", isDirectory: true)
        indexURL = directory.appendingPathComponent("index.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
    }

    // MARK: - Mutations

    func add(input: String, output: String, provider: String) {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty, !trimmedOutput.isEmpty else { return }
        // Re-translating the same text is not a new history row.
        if let first = records.first,
           first.input == trimmedInput, first.output == trimmedOutput {
            return
        }
        records.insert(TranslationRecord(id: UUID(), date: Date(),
                                         input: trimmedInput, output: trimmedOutput,
                                         provider: provider, isFavorite: false),
                       at: 0)
        trim()
        scheduleSave()
        onChange?()
    }

    func toggleFavorite(_ id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].isFavorite.toggle()
        scheduleSave()
        onChange?()
    }

    func remove(_ id: UUID) {
        let before = records.count
        records.removeAll { $0.id == id }
        guard records.count != before else { return }
        scheduleSave()
        onChange?()
    }

    func clear() {
        guard !records.isEmpty else { return }
        records.removeAll()
        scheduleSave(immediate: true)
        onChange?()
    }

    /// Favourites first, then newest first — the panel's display order.
    var displayRecords: [TranslationRecord] {
        let favorites = records.filter(\.isFavorite)
        let others = records.filter { !$0.isFavorite }
        return favorites + others
    }

    // MARK: - Trimming

    private func trim() {
        guard records.count > Self.limit else { return }
        var kept: [TranslationRecord] = []
        kept.reserveCapacity(records.count)
        var nonFavoriteCount = 0
        for record in records {
            if record.isFavorite {
                kept.append(record)
            } else if nonFavoriteCount < Self.limit {
                kept.append(record)
                nonFavoriteCount += 1
            }
        }
        records = kept
    }

    // MARK: - Persistence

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

    private func performSave() {
        pendingSave = nil
        let snapshot = records
        let url = indexURL
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([TranslationRecord].self, from: data) else {
            return
        }
        records = decoded.filter { !$0.input.isEmpty && !$0.output.isEmpty }
    }
}
