//
//  ShareStore.swift
//  jj-type
//
//  Persistence for LAN sharing (UserDefaults) plus the on-disk share storage:
//
//    ~/Library/Application Support/JJType/Share/storage/<item-id>/<name>
//    ~/Library/Application Support/JJType/Share/Trash/...
//
//  One subfolder per COPY item so two shared files with the same name can
//  never overwrite each other.
//

import Foundation

@MainActor
final class ShareStore {
    enum Key {
        static let items = "jjtype.share.items"
        static let enabled = "jjtype.share.enabled"
        static let port = "jjtype.share.port"
        static let location = "jjtype.share.location"
    }

    /// Fixed id for the synthetic "share folder" entry guests see first.
    nonisolated static let shareFolderID = UUID(uuidString: "F01DE000-0000-4000-8000-000000000001")!

    var onChange: (() -> Void)?

    private let defaults: UserDefaults
    private(set) var items: [ShareItem]
    private(set) var isEnabled: Bool
    /// User-chosen folder for COPY payloads; nil → the app's default storage.
    private(set) var customLocation: URL?
    var port: UInt16 {
        didSet {
            guard port != oldValue else { return }
            defaults.set(Int(port), forKey: Key.port)
        }
    }

    nonisolated static let defaultPort: UInt16 = 8899

    // MARK: - Locations

    nonisolated static var root: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return support.appendingPathComponent("JJType/Share", isDirectory: true)
    }

    nonisolated static var storageRoot: URL {
        root.appendingPathComponent("storage", isDirectory: true)
    }

    nonisolated static var trashRoot: URL {
        root.appendingPathComponent("Trash", isDirectory: true)
    }

    /// Where COPY payloads live: the user's folder when set, else the default.
    var shareLocation: URL { customLocation ?? Self.storageRoot }

    /// nil restores the default location.
    func setCustomLocation(_ url: URL?) {
        let standardized = url?.standardizedFileURL
        guard standardized?.path != customLocation?.path else { return }
        customLocation = standardized
        if let standardized {
            defaults.set(standardized.path, forKey: Key.location)
            try? FileManager.default.createDirectory(at: standardized,
                                                     withIntermediateDirectories: true)
        } else {
            defaults.removeObject(forKey: Key.location)
        }
        onChange?()
    }

    // MARK: - Init

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Key.items),
           let decoded = try? JSONDecoder().decode([ShareItem].self, from: data) {
            items = decoded
        } else {
            items = []
        }
        isEnabled = defaults.bool(forKey: Key.enabled)
        if let path = defaults.string(forKey: Key.location), !path.isEmpty {
            customLocation = URL(fileURLWithPath: path, isDirectory: true)
        }
        let storedPort = defaults.integer(forKey: Key.port)
        port = storedPort > 1023 && storedPort < 65535
            ? UInt16(storedPort) : Self.defaultPort
        try? FileManager.default.createDirectory(at: Self.storageRoot,
                                                 withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.trashRoot,
                                                 withIntermediateDirectories: true)
    }

    // MARK: - Mutations

    func insert(_ item: ShareItem) {
        items.append(item)
        persist()
    }

    func update(_ item: ShareItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        guard items[index] != item else { return }
        items[index] = item
        persist()
    }

    /// Removes the record. COPY payloads are moved to the Trash by the caller
    /// (ShareService), which knows whether the item was actually prepared.
    func removeItem(id: UUID) {
        let before = items.count
        items.removeAll { $0.id == id }
        guard items.count != before else { return }
        persist()
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Key.enabled)
        onChange?()
    }

    // MARK: - Sizes

    /// Total size of a file or folder. `enumerator(at:)` yields NSURL, never
    /// String — a `as? String` cast silently skips every entry (the cleaner's
    /// "0 bytes" lesson).
    nonisolated static func totalSize(of url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return 0
        }
        if !isDirectory.boolValue {
            return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var total: Int64 = 0
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        if let enumerator = FileManager.default.enumerator(at: url,
                                                           includingPropertiesForKeys: Array(keys)) {
            for case let child as URL in enumerator {
                guard let values = try? child.resourceValues(forKeys: keys),
                      values.isRegularFile == true else { continue }
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: - Persistence

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Key.items)
        }
        onChange?()
    }
}
