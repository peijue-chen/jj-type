//
//  ClipboardHistoryPrefs.swift
//  jj-type
//
//  The clipboard module's own UserDefaults slice (`jjtype.clipboard.*`) plus the
//  formatting helpers its surfaces share. The settings window is deliberately
//  not involved: the panel owns these toggles so the module stays self-contained.
//

import AppKit

/// Panel type filter. The raw value is what lands in UserDefaults, so a value a
/// future build introduces degrades to 全部 instead of an empty list.
enum ClipboardKindFilter: String, CaseIterable {
    case all
    case text
    case image
    case file

    var title: String {
        switch self {
        case .all: return "全部"
        case .text: return "文本"
        case .image: return "图片"
        case .file: return "文件"
        }
    }

    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .text: return "text.alignleft"
        case .image: return "photo"
        case .file: return "doc.on.doc"
        }
    }

    /// Row-0 hint when the filter is on but the search box is empty.
    var emptyHint: String {
        switch self {
        case .all: return "还没有剪贴板记录 · 复制点什么试试"
        case .text: return "还没有文本记录"
        case .image: return "还没有图片记录"
        case .file: return "还没有文件记录 · 在 Finder 里 ⌘C 复制文件试试"
        }
    }

    /// 0-based index of the next filter (⌥F cycles).
    var next: ClipboardKindFilter {
        let all = ClipboardKindFilter.allCases
        guard let index = all.firstIndex(of: self) else { return .all }
        return all[(index + 1) % all.count]
    }
}

enum ClipboardHistoryPrefs {
    private static let defaults = UserDefaults.standard
    private static let filterKey = "jjtype.clipboard.filter"
    private static let recordFilesKey = "jjtype.clipboard.recordFiles"
    private static let exportCopiesFilesKey = "jjtype.clipboard.exportCopiesFiles"

    /// Type filter, remembered across reopenings.
    static var filter: ClipboardKindFilter {
        get { ClipboardKindFilter(rawValue: defaults.string(forKey: filterKey) ?? "") ?? .all }
        set {
            guard newValue.rawValue != defaults.string(forKey: filterKey) else { return }
            defaults.set(newValue.rawValue, forKey: filterKey)
        }
    }

    /// Recording Finder file copies. ON by default: a missing key must mean the
    /// new behaviour, never "silently stopped recording".
    static var recordsFiles: Bool {
        get { defaults.object(forKey: recordFilesKey) as? Bool ?? true }
        set {
            guard newValue != recordsFiles else { return }
            defaults.set(newValue, forKey: recordFilesKey)
        }
    }

    /// Whether an export also copies the referenced file payloads (off: the
    /// export writes metadata + the pasteboard paths, not gigabytes).
    static var exportCopiesFiles: Bool {
        get { defaults.object(forKey: exportCopiesFilesKey) as? Bool ?? false }
        set {
            guard newValue != exportCopiesFiles else { return }
            defaults.set(newValue, forKey: exportCopiesFilesKey)
        }
    }
}

/// Sizes / counts / paths for clipboard rows and the export sheet.
nonisolated enum ClipboardFormat {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        return formatter
    }()

    /// `nil` means "not measured (yet)" — a folder whose walk ran out of budget
    /// renders as nothing rather than a misleading 0 KB.
    static func size(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "" }
        return byteFormatter.string(fromByteCount: bytes)
    }

    static func size(_ bytes: Int64) -> String {
        byteFormatter.string(fromByteCount: bytes)
    }

    /// Home-relative path, so a row's subtitle stays readable at 600 pt.
    static func shortPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) { return "~" + path.dropFirst(home.count) }
        return path
    }
}
