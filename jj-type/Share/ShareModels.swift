//
//  ShareModels.swift
//  jj-type
//
//  Value types for LAN sharing: one `ShareItem` is one file/folder offered to
//  the local network. COPY mode keeps an independent copy inside the app's
//  share storage (visitors may delete it); LINK mode only points at an
//  existing path — including files inside a mounted encrypted vault — and is
//  therefore read-only for visitors.
//

import Foundation

nonisolated struct ShareItem: Codable, Identifiable, Equatable, Sendable {
    nonisolated enum Mode: String, Codable, Sendable {
        /// Independent copy in `~/Library/Application Support/JJType/Share/storage`.
        case copy
        /// The original file/folder (or a mounted vault path) served in place.
        case link
    }

    let id: UUID
    var name: String
    var mode: Mode
    var isFolder: Bool
    /// LINK mode, non-vault: absolute path of the original.
    var sourcePath: String? = nil
    /// COPY mode: absolute path of the payload inside the share storage.
    var storagePath: String? = nil
    /// LINK mode, vault source: the vault record + path relative to its mount.
    var vaultID: UUID? = nil
    var vaultRelativePath: String? = nil
    var addedAt: Date
    /// Filled in asynchronously after adding (folder sizes can take a while).
    var sizeBytes: Int64? = nil
    /// Optional per-item additional password: guests must supply it (in
    /// addition to the global session code) to open this share.
    var accessCode: String? = nil
    /// Optional expiry date. Once passed, the share is unavailable through
    /// every access path (including the admin code) until removed or changed.
    var expiresAt: Date? = nil

    func isExpired(at date: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return date >= expiresAt
    }

    var modeLabel: String { mode == .copy ? "复制" : "链接" }

    /// Path shown in the settings row (resolved later for vault items).
    var displayPath: String {
        if let storagePath { return storagePath }
        if let sourcePath { return sourcePath }
        return ""
    }

    func hasSameSource(as otherPath: String) -> Bool {
        guard let sourcePath else { return false }
        return URL(fileURLWithPath: sourcePath).standardizedFileURL.path
            == URL(fileURLWithPath: otherPath).standardizedFileURL.path
    }
}

/// Immutable snapshot handed to the HTTP server. The server never touches
/// settings or the vault manager: resolution (mounted? missing?) has already
/// happened on the main actor, so a locked vault simply arrives as a nil
/// `rootPath` with a human reason.
nonisolated struct ShareSnapshot: Sendable {
    nonisolated struct Entry: Sendable {
        let id: UUID
        let name: String
        let mode: ShareItem.Mode
        let isFolder: Bool
        /// Absolute on-disk root, nil when unavailable (source gone / vault locked).
        let rootPath: String?
        let unavailableReason: String?
        /// Only COPY payloads may be deleted from the web page: they are ours.
        let deletable: Bool
        let sizeBytes: Int64?
        /// The user-chosen share folder shown as a read-only root on the web.
        var isShareFolder: Bool = false
        /// The underlying file is gone for good (not merely locked): the web
        /// page hides these entries instead of listing a dead card.
        var missing: Bool = false
        /// Optional per-item additional access code (never sent to the web page).
        var accessCode: String? = nil
        /// Optional expiry timestamp, evaluated by the server on every request.
        var expiresAt: Date? = nil

        func isExpired(at date: Date = Date()) -> Bool {
            guard let expiresAt else { return false }
            return date >= expiresAt
        }
    }

    let entries: [Entry]
    let accessCode: String
    let trashRoot: String
    /// Whether guests may upload files into the user-chosen share folder.
    var uploadsEnabled: Bool = false
    /// Absolute path of the user-chosen share folder (upload target), nil when
    /// the default internal storage is in use.
    var uploadRootPath: String? = nil
    /// Shared text note shown on the web page (read / write / clear).
    var sharedText: String = ""
    var sharedTextUpdatedAt: Date? = nil

    static let empty = ShareSnapshot(entries: [], accessCode: "", trashRoot: "")
}

nonisolated enum ShareError: LocalizedError, Sendable {
    case alreadyShared
    case missingSource
    case insideStorage
    case vaultLocked
    case invalidSource
    case copyFailed(String)
    case storageFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyShared:
            return "这个文件或文件夹已经在共享列表中"
        case .missingSource:
            return "找不到要共享的文件，它可能已被移动或删除"
        case .insideStorage:
            return "不能共享共享目录自身的内容"
        case .vaultLocked:
            return "保险箱已锁定，请先解锁再添加"
        case .invalidSource:
            return "只能添加保险箱内的文件或文件夹"
        case .copyFailed(let detail):
            return "复制失败：\(detail)"
        case .storageFailed(let detail):
            return "写入共享目录失败：\(detail)"
        }
    }
}

nonisolated enum ShareAccessCode {
    private static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    static func generate(length: Int = 6) -> String {
        String((0..<length).map { _ in
            alphabet[Int.random(in: 0..<alphabet.count)]
        })
    }
}

nonisolated enum ShareFormat {
    static func size(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "zh_Hans_CN")
        return formatter
    }()

    static func date(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}

nonisolated enum ShareNotification {
    /// Posted on the main actor whenever service state, the item list or the
    /// resolved availability of an item changes.
    static let changed = Notification.Name("jjTypeShareServiceChanged")
}

extension Notification.Name {
    static let shareServiceChanged = ShareNotification.changed
}
