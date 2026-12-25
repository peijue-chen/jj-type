//
//  CleanerModels.swift
//  jj-type
//
//  Value types shared by the cleaner scanner, service and window. Everything
//  here is plain data: the scanner produces it, the pages select from it and
//  the service consumes it. No AppKit, no file IO.
//

import AppKit
import Foundation

// MARK: - Categories

nonisolated enum CleanCategory: String, CaseIterable {
    case smart
    case largeFiles
    case duplicates
    case uninstaller
    case privacy
    case trash

    var title: String {
        switch self {
        case .smart: return "智能清理"
        case .largeFiles: return "大文件"
        case .duplicates: return "重复文件"
        case .uninstaller: return "应用卸载"
        case .privacy: return "隐私清理"
        case .trash: return "废纸篓"
        }
    }

    var subtitle: String {
        switch self {
        case .smart: return "缓存、日志、Xcode 派生数据与旧备份"
        case .largeFiles: return "按体积与最后访问时间找出占空间的文件"
        case .duplicates: return "按内容比对，找出完全相同的多个副本"
        case .uninstaller: return "卸载应用并清理关联的偏好与缓存"
        case .privacy: return "浏览器缓存与历史记录"
        case .trash: return "查看并清空废纸篓"
        }
    }

    var symbol: String {
        switch self {
        // `app.badge.minus` does NOT exist in SF Symbols, so the 应用卸载
        // tile rendered as a bare orange gradient with no glyph.
        case .uninstaller: return "xmark.app.fill"
        case .smart: return "sparkles"
        case .largeFiles: return "externaldrive.fill"
        case .duplicates: return "doc.on.doc.fill"
        case .privacy: return "hand.raised.fill"
        case .trash: return "trash.fill"
        }
    }

    /// Sidebar / card gradient. Every category gets its own hue so the
    /// sidebar reads as distinct places instead of one long violet list
    /// (the CleanMyMac look), while `smart` keeps the brand violet.
    @MainActor var colors: [NSColor] {
        switch self {
        case .smart:
            return [Theme.accent, Theme.accentDeep]
        case .largeFiles:
            return [NSColor(srgbRed: 0.22, green: 0.60, blue: 0.98, alpha: 1),
                    NSColor(srgbRed: 0.15, green: 0.78, blue: 0.85, alpha: 1)]
        case .duplicates:
            return [NSColor(srgbRed: 0.88, green: 0.36, blue: 0.72, alpha: 1),
                    NSColor(srgbRed: 0.56, green: 0.34, blue: 0.94, alpha: 1)]
        case .uninstaller:
            return [NSColor(srgbRed: 0.98, green: 0.55, blue: 0.22, alpha: 1),
                    NSColor(srgbRed: 0.95, green: 0.32, blue: 0.42, alpha: 1)]
        case .privacy:
            return [NSColor(srgbRed: 0.20, green: 0.78, blue: 0.55, alpha: 1),
                    NSColor(srgbRed: 0.16, green: 0.62, blue: 0.78, alpha: 1)]
        case .trash:
            return [NSColor(srgbRed: 0.52, green: 0.56, blue: 0.64, alpha: 1),
                    NSColor(srgbRed: 0.34, green: 0.37, blue: 0.45, alpha: 1)]
        }
    }
}

// MARK: - Deletion policy

/// How an item is removed. Caches and logs are deleted directly; anything the
/// user might want back (documents, app bundles, related files) goes to the
/// Trash so the operation stays reversible.
nonisolated enum DeletePolicy: String {
    case direct
    case trash

    var displayName: String {
        switch self {
        case .direct: return "直接删除"
        case .trash: return "移到废纸篓"
        }
    }
}

/// What kind of thing an item is. Drives the row icon and the icon Finder
/// would show, so a user recognises the file before deleting it.
nonisolated enum CleanItemKind: String {
    case app
    case folder
    case archive
    case image
    case video
    case audio
    case document
    case database
    case diskImage
    case code
    case cache
    case log
    case preference
    case other

    var symbol: String {
        switch self {
        case .app: return "app.fill"
        case .folder: return "folder.fill"
        case .archive: return "doc.zipper"
        case .image: return "photo.fill"
        case .video: return "film.fill"
        case .audio: return "music.note"
        case .document: return "doc.text.fill"
        case .database: return "cylinder.split.1x2.fill"
        case .diskImage: return "externaldrive.fill.badge.plus"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .cache: return "shippingbox.fill"
        case .log: return "doc.text.magnifyingglass"
        case .preference: return "slider.horizontal.3"
        case .other: return "doc.fill"
        }
    }

    /// Row icon tint. Theme.accent for app bundles keeps the brand colour.
    @MainActor var color: NSColor {
        switch self {
        case .app: return Theme.accent
        case .folder: return .systemBlue
        case .archive: return .systemBrown
        case .image: return .systemPink
        case .video: return .systemPurple
        case .audio: return .systemRed
        case .document: return .systemTeal
        case .database: return .systemIndigo
        case .diskImage: return .systemOrange
        case .code: return .systemGreen
        case .cache, .log, .preference, .other: return .secondaryLabelColor
        }
    }
}

// MARK: - Items and groups

nonisolated struct CleanItem: Identifiable {
    let id: UUID
    let url: URL
    let displayName: String
    /// Secondary line (path, bundle id, "应用数据" …).
    let detail: String?
    let byteSize: Int64
    let isDirectory: Bool
    let lastAccess: Date?
    let policy: DeletePolicy
    /// Privacy items target files inside TCC-protected folders (Safari history)
    /// and therefore opt out of the "never delete inside" subtree guard.
    let allowSensitive: Bool
    /// Icon / row styling. Defaults to folder or other, refined by the helpers.
    let kind: CleanItemKind
    /// Why this file exists, in one sentence. Shown on the row and in the
    /// detail panel so the user knows what they are about to remove.
    var hint: String?
    /// AI-written explanation (filled lazily by the detail panel when a
    /// provider is configured). Never persisted.
    var advice: String?
    var isSelected: Bool

    /// `id` is injectable so list rows can carry the id of the model they
    /// stand for: the uninstaller renders `CleanApp`s through `CleanItem`
    /// rows, and a fresh UUID per reload meant a clicked row's id matched no
    /// app — related files stayed empty and 卸载 stayed disabled.
    init(url: URL,
         id: UUID = UUID(),
         displayName: String? = nil,
         detail: String? = nil,
         byteSize: Int64,
         isDirectory: Bool = false,
         lastAccess: Date? = nil,
         policy: DeletePolicy,
         allowSensitive: Bool = false,
         kind: CleanItemKind? = nil,
         hint: String? = nil,
         isSelected: Bool = false) {
        self.id = id
        self.url = url
        self.displayName = displayName ?? url.lastPathComponent
        self.detail = detail
        self.byteSize = byteSize
        self.isDirectory = isDirectory
        self.lastAccess = lastAccess
        self.policy = policy
        self.allowSensitive = allowSensitive
        self.kind = kind ?? (isDirectory ? .folder : CleanItemKind.infer(from: url))
        self.hint = hint
        self.advice = nil
        self.isSelected = isSelected
    }
}

nonisolated extension CleanItemKind {
    /// Extension-based guess. Only used when the caller has no better signal.
    static func infer(from url: URL) -> CleanItemKind {
        if url.pathExtension.lowercased() == "app" { return .app }
        switch url.pathExtension.lowercased() {
        case "zip", "gz", "tar", "rar", "7z", "bz2", "xz", "tgz":
            return .archive
        case "png", "jpg", "jpeg", "heic", "gif", "tiff", "webp", "psd", "raw":
            return .image
        case "mp4", "mov", "mkv", "avi", "m4v", "webm":
            return .video
        case "mp3", "m4a", "wav", "flac", "aiff", "aac":
            return .audio
        case "pdf", "doc", "docx", "pages", "txt", "md", "rtf", "key", "ppt", "pptx", "xls", "xlsx", "numbers":
            return .document
        case "sqlite", "db", "realm", "sqlite3", "db-wal", "db-shm":
            return .database
        case "dmg", "iso", "sparsebundle", "img":
            return .diskImage
        case "swift", "m", "h", "c", "cpp", "js", "ts", "py", "go", "rs", "java", "kt", "json", "yaml", "yml":
            return .code
        case "log", "crash", "diag", "ips":
            return .log
        case "plist":
            return .preference
        default:
            return .other
        }
    }
}

nonisolated struct CleanGroup: Identifiable {
    let id: UUID
    let category: CleanCategory
    let title: String
    let subtitle: String
    let symbol: String
    var items: [CleanItem]

    init(category: CleanCategory,
         title: String,
         subtitle: String,
         symbol: String,
         items: [CleanItem]) {
        self.id = UUID()
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.items = items
    }

    var totalSize: Int64 { items.reduce(0) { $0 + $1.byteSize } }
    var selectedSize: Int64 { items.filter(\.isSelected).reduce(0) { $0 + $1.byteSize } }
    var selectedItems: [CleanItem] { items.filter(\.isSelected) }
    var selectedCount: Int { items.filter(\.isSelected).count }
    var isAllSelected: Bool { !items.isEmpty && items.allSatisfy(\.isSelected) }
    var isPartiallySelected: Bool { items.contains(where: \.isSelected) && !isAllSelected }

    mutating func setAllSelected(_ selected: Bool) {
        for index in items.indices { items[index].isSelected = selected }
    }
}

// MARK: - Applications

nonisolated struct CleanApp: Identifiable {
    let id: UUID
    let url: URL
    let bundleIdentifier: String?
    let name: String
    let version: String?
    let byteSize: Int64
    var relatedItems: [CleanItem]
    var isRunning: Bool

    init(url: URL,
         bundleIdentifier: String?,
         name: String,
         version: String?,
         byteSize: Int64,
         relatedItems: [CleanItem],
         isRunning: Bool) {
        self.id = UUID()
        self.url = url
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.version = version
        self.byteSize = byteSize
        self.relatedItems = relatedItems
        self.isRunning = isRunning
    }

    var relatedSize: Int64 { relatedItems.reduce(0) { $0 + $1.byteSize } }
    var totalSize: Int64 { byteSize + relatedSize }
    var selectedRelatedItems: [CleanItem] { relatedItems.filter(\.isSelected) }
}

// MARK: - Warnings

nonisolated struct CleanWarning: Identifiable {
    let id: UUID
    let title: String
    let message: String
    let needsFullDiskAccess: Bool

    init(title: String, message: String, needsFullDiskAccess: Bool = false) {
        self.id = UUID()
        self.title = title
        self.message = message
        self.needsFullDiskAccess = needsFullDiskAccess
    }
}

// MARK: - Progress

nonisolated struct CleanProgress {
    enum Phase {
        case scanning
        case deleting
    }

    var phase: Phase
    var scannedCount: Int
    var foundBytes: Int64
    var currentPath: String
    /// Deleting only: completed / total items.
    var completed: Int
    var total: Int

    init(phase: Phase,
         scannedCount: Int = 0,
         foundBytes: Int64 = 0,
         currentPath: String = "",
         completed: Int = 0,
         total: Int = 0) {
        self.phase = phase
        self.scannedCount = scannedCount
        self.foundBytes = foundBytes
        self.currentPath = currentPath
        self.completed = completed
        self.total = total
    }
}

// MARK: - Scan results

nonisolated struct SmartScanResult {
    var groups: [CleanGroup]
    var warnings: [CleanWarning]
}

nonisolated struct LargeFilesScanResult {
    var items: [CleanItem]
    var truncated: Bool
    var scannedCount: Int
}

// MARK: - Duplicates

/// One set of byte-identical files. Every item carries the same policy
/// (`.trash`) and the same byte size; the page guarantees at least one copy
/// stays unchecked so a group can never be deleted completely.
nonisolated struct DuplicateGroup: Identifiable {
    let id: UUID
    let byteSize: Int64
    var items: [CleanItem]

    init(id: UUID = UUID(), byteSize: Int64, items: [CleanItem]) {
        self.id = id
        self.byteSize = byteSize
        self.items = items
    }

    var displayName: String { items.first?.displayName ?? "" }
    var selectedItems: [CleanItem] { items.filter(\.isSelected) }
    var selectedSize: Int64 { selectedItems.reduce(0) { $0 + $1.byteSize } }
    /// Space freed when one copy is kept and every other copy is removed.
    var reclaimableIfKeepOne: Int64 { byteSize * Int64(max(0, items.count - 1)) }
}

nonisolated struct DuplicatesScanResult {
    /// Sorted by reclaimable space, capped by the scanner (`truncated` true
    /// when more groups existed than are shown).
    var groups: [DuplicateGroup]
    var totalGroups: Int
    var totalReclaimable: Int64
    var truncated: Bool
    var scannedCount: Int
}

nonisolated struct UninstallerScanResult {
    var apps: [CleanApp]
    var warnings: [CleanWarning]
}

nonisolated struct PrivacyScanResult {
    var groups: [CleanGroup]
    var warnings: [CleanWarning]
}

nonisolated struct TrashScanResult {
    var items: [CleanItem]
    var permissionDenied: Bool
}

// MARK: - Deletion result

nonisolated struct CleanFailure: Identifiable {
    let id: UUID
    let url: URL
    let reason: String

    init(url: URL, reason: String) {
        self.id = UUID()
        self.url = url
        self.reason = reason
    }
}

nonisolated struct CleanResult {
    var directCount: Int = 0
    var trashedCount: Int = 0
    var directBytes: Int64 = 0
    var trashedBytes: Int64 = 0
    var failures: [CleanFailure] = []

    var totalCount: Int { directCount + trashedCount }
    var totalBytes: Int64 { directBytes + trashedBytes }
    /// Space actually reclaimed right now (trashed items still occupy disk).
    var freedBytes: Int64 { directBytes }
}
