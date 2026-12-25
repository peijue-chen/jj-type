//
//  CleanerSafety.swift
//  jj-type
//
//  Last line of defence before anything is removed. The scanner only proposes
//  paths, the pages only select them, and the service re-validates every URL
//  here immediately before deletion. Rules are deliberately conservative:
//  allowed roots only, no symlinks, no protected roots, no protected subtrees.
//

import Foundation

nonisolated enum CleanerSafety {

    // MARK: - Roots

    private static var home: String { NSHomeDirectory() }

    /// Paths that may never be deleted themselves. Children are still allowed
    /// unless they fall into `protectedSubtrees` (e.g. Safari history lives
    /// inside ~/Library/Safari, which is protected as a whole).
    private static var protectedExact: Set<String> {
        [
            "/", "/System", "/usr", "/bin", "/sbin", "/etc", "/var", "/private",
            "/Applications", "/Library", "/Users", "/Volumes",
            home,
            home + "/Library",
            home + "/Documents",
            home + "/Desktop",
            home + "/Downloads",
            home + "/Pictures",
            home + "/Movies",
            home + "/Music",
            home + "/Public",
            home + "/Library/Caches",
            home + "/Library/Logs",
            home + "/Library/Safari",
            home + "/Library/Application Support/Google/Chrome",
            home + "/Library/Application Support/Microsoft Edge",
            home + "/Library/Application Support/Firefox",
            home + "/Library/Application Support/MobileSync",
            home + "/Library/Application Support/MobileSync/Backup",
            home + "/Library/Developer/Xcode/DerivedData",
            home + "/.Trash",
            home + "/Library/Preferences/com.aigens.jj-type.plist",
            Bundle.main.bundleURL.standardizedFileURL.path,
        ]
    }

    /// Subtrees that are never touched, even when a child path is proposed.
    /// These hold credentials, mail, cloud documents or JJType's own data.
    private static var protectedSubtrees: [String] {
        [
            home + "/Library/Mail",
            home + "/Library/Messages",
            home + "/Library/Keychains",
            home + "/Library/Mobile Documents",
            home + "/Library/CloudStorage",
            home + "/Library/Group Containers",
            home + "/Library/Application Support/JJType",
            home + "/Library/Application Support/com.apple.sharedfilelist",
            home + "/Library/Application Support/AddressBook",
            home + "/Library/Application Support/CallHistoryDB",
        ]
    }

    /// Deletion is only ever allowed below one of these roots.
    private static var allowedRoots: [String] {
        [
            home,
            "/Applications",
            home + "/Applications",
        ]
    }

    /// Folders that must survive even when a page offers something inside
    /// them: deleting `~/Library/Developer` (or an app folder) would take a
    /// whole toolchain with it. Matched EXACTLY — their children are normal
    /// items (an uninstaller prefs plist, an app inside ~/Applications, a
    /// Developer/Xcode folder). The old prefix check rejected every child too,
    /// which silently blocked those deletions.
    private static var neverRemoveSubtrees: [String] {
        [
            home + "/Library/Developer",
            // Indivisible Xcode tree: its children (DerivedData, DeviceSupport,
            // Archives …) are deleted individually, the parent never is.
            home + "/Library/Developer/Xcode",
            home + "/Library/Preferences",
            home + "/Applications",
        ]
    }

    /// Folders that may be cleaned INSIDE (their children are normal items —
    /// an app's Application Support / Containers / WebKit folder) but never
    /// removed as a whole.
    private static var neverRemoveItself: [String] {
        neverRemoveSubtrees + [
            home + "/Library/Application Support",
            home + "/Library/Containers",
            home + "/Library/Group Containers",
            home + "/Library/HTTPStorages",
            home + "/Library/WebKit",
            home + "/Library/Saved Application State",
        ]
    }

    // MARK: - Hotspots

    /// Depth is depth: `~/Library/Caches/<id>` sits one level below a
    /// protected root, so it counts as a safe hotspot even though it is only
    /// 4 segments deep. The standard user folders are hotspots for the same
    /// reason — files sitting DIRECTLY in Desktop / Documents / Downloads /
    /// Pictures / Movies / Music are ordinary user data, and the old 5-segment
    /// floor rejected every one of them ("未通过安全检查"). Everything else
    /// still needs 5+ segments.
    private static var shortcuts: [String] {
        [
            home + "/Library/Caches/",
            home + "/Desktop/",
            home + "/Documents/",
            home + "/Downloads/",
            home + "/Pictures/",
            home + "/Movies/",
            home + "/Music/",
            home + "/Public/",
        ]
    }

    // MARK: - Validation

    /// True when `url` is safe to remove. `allowSensitive` is used by the
    /// privacy page for files inside TCC-protected browser folders; it only
    /// bypasses the subtree guard, never the exact-path or symlink guards.
    static func isDeletable(_ url: URL, allowSensitive: Bool = false) -> Bool {
        guard url.isFileURL else { return false }

        let rawPath = url.path
        guard !rawPath.isEmpty, !rawPath.contains("/../"), !rawPath.hasSuffix("/..") else {
            return false
        }

        let standardized = url.standardizedFileURL
        let path = standardized.path

        // Never follow a symlink: the link itself is rejected, and a symlink
        // anywhere in the ancestry is rejected by the resolved-path comparison.
        if (try? standardized.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            return false
        }
        let resolved = standardized.resolvingSymlinksInPath().path
        guard resolved == path else { return false }

        guard allowedRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else {
            return false
        }
        guard !protectedExact.contains(path) else { return false }

        // ~/.Trash children are handled ONLY by emptyTrashDirectly, which
        // scopes the check to a direct child of ~/.Trash. Without this the
        // generic depth rule rejected them (3 segments) and 智能清理's trash
        // group failed on every item, while a `.trash` policy would have
        // moved them INTO the trash it was emptying.
        // NOTE: splitting an ABSOLUTE path keeps one empty leading component:
        // "/Users/x/.Trash/a.txt" counts 5, so the parent's own count + 1.
        let trashRoot = home + "/.Trash"
        if path.hasPrefix(trashRoot + "/") {
            return path.split(separator: "/").count == trashRoot.split(separator: "/").count + 1
        }

        if !allowSensitive,
           protectedSubtrees.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            return false
        }

        if neverRemoveItself.contains(path) { return false }

        // Depth guard: /Applications/Foo.app is the shallowest allowed item,
        // an app-level cache folder is the one home shortcut, and everything
        // else must sit at least 5 segments deep (…/Library/Logs/x).
        let depth = path.split(separator: "/").count
        if path.hasPrefix("/Applications/") {
            // Only bundles: `/Applications/README.txt` is not ours to delete.
            guard depth >= 2, path.hasSuffix(".app") else { return false }
        } else if path.hasPrefix(home + "/Applications/") {
            // Same rule for the user Applications folder (one segment deeper).
            guard depth >= 4, path.hasSuffix(".app") else { return false }
        } else if shortcuts.contains(where: { path.hasPrefix($0) }) {
            guard depth >= 4 else { return false }
            // A direct child of a standard user folder must be a plain file:
            // a folder sitting right on the Desktop (a project, an app
            // folder) stays protected, deeper descendants keep the normal
            // 5-segment rule.
            let isDirectChildOfUserFolder = ["Desktop", "Documents", "Downloads",
                                             "Pictures", "Movies", "Music", "Public"].contains {
                standardized.deletingLastPathComponent().path == home + "/" + $0
            }
            if isDirectChildOfUserFolder {
                guard (try? standardized.resourceValues(forKeys: [.isRegularFileKey]))?
                    .isRegularFile == true else { return false }
            }
        } else if path.hasPrefix(home + "/"),
                  depth == home.split(separator: "/").count + 1 {
            // A plain FILE sitting directly in the home folder (the duplicate
            // finder can surface ~/report copy.pdf): top-level FOLDERS such as
            // ~/Projects stay off-limits, plain files are ordinary user data.
            guard (try? standardized.resourceValues(forKeys: [.isRegularFileKey]))?
                .isRegularFile == true else { return false }
        } else {
            guard depth >= 5 else { return false }
        }

        return true
    }

    /// Drops duplicates and any item nested inside another selected item, so
    /// a parent folder and its child are never deleted twice (the second
    /// removal would fail and pollute the result).
    static func normalizedSelection(_ urls: [URL]) -> [URL] {
        let unique = Array(Set(urls.map { $0.standardizedFileURL }))
            .sorted { $0.path.count < $1.path.count }
        var result: [URL] = []
        for url in unique {
            let path = url.path
            let nested = result.contains { parent in
                path == parent.path || path.hasPrefix(parent.path + "/")
            }
            if !nested { result.append(url) }
        }
        return result
    }

    /// Human-readable reason for a rejected path (shown in the failure list).
    static func rejectionReason(for url: URL) -> String {
        if !url.isFileURL { return "不是本地文件" }
        if url.path.contains("/../") { return "路径包含 .." }
        let standardized = url.standardizedFileURL
        if (try? standardized.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            return "符号链接，已跳过"
        }
        if standardized.resolvingSymlinksInPath().path != standardized.path {
            return "路径中包含符号链接，已跳过"
        }
        if protectedExact.contains(standardized.path) {
            return "受保护的系统或用户目录"
        }
        if protectedSubtrees.contains(where: {
            standardized.path == $0 || standardized.path.hasPrefix($0 + "/")
        }) {
            return "受保护的数据目录"
        }
        if !allowedRoots.contains(where: {
            standardized.path == $0 || standardized.path.hasPrefix($0 + "/")
        }) {
            return "不在允许清理的范围内"
        }
        return "未通过安全检查"
    }
}
