//
//  CleanerService.swift
//  jj-type
//
//  Executes deletions. It never decides WHAT to delete — every URL comes from
//  a page and is re-validated through CleanerSafety right before removal.
//  Runs off the main actor: a big cache hierarchy can take seconds.
//

import AppKit
import Foundation

nonisolated enum CleanerService {

    // MARK: - Delete

    /// Removes `items` according to each item's policy. One failure never
    /// aborts the batch — it is collected and reported at the end.
    static func delete(items: [CleanItem],
                       progress: @escaping @Sendable (CleanProgress) -> Void) -> CleanResult {
        var result = CleanResult()

        // Selections can contain both a folder and something inside it (the
        // app uninstaller offers bundle + related files). Nested paths are
        // dropped so nothing is deleted twice.
        // Sorted shortest-first so a PARENT is always processed before its
        // children: the old order-dependent check missed "child then parent"
        // and tried to delete a tree whose parent had already gone.
        let sorted = items.sorted { $0.url.path.count < $1.url.path.count }
        var ordered: [(item: CleanItem, url: URL)] = []
        for item in sorted {
            let url = item.url.standardizedFileURL
            let nested = ordered.contains { existing in
                url.path == existing.url.path || url.path.hasPrefix(existing.url.path + "/")
            }
            guard !nested else { continue }
            ordered.append((item, url))
        }

        let total = ordered.count
        var completed = 0

        for (item, url) in ordered {
            if Task.isCancelled {
                // Report the abort so the footer stops showing a half-done
                // "已完成 n / total" — the caller also checks isCancelled.
                progress(CleanProgress(phase: .deleting, completed: completed, total: total))
                break
            }
            autoreleasepool {
                if !FileManager.default.fileExists(atPath: url.path) {
                    // Already gone (another cleaner, a reboot) — not an error.
                    completed += 1
                    return
                }
                guard CleanerSafety.isDeletable(url, allowSensitive: item.allowSensitive) else {
                    result.failures.append(CleanFailure(url: url,
                                                        reason: CleanerSafety.rejectionReason(for: url)))
                    CleanerLog.note("REJECT \(item.policy.rawValue) \(url.path)")
                    completed += 1
                    return
                }

                do {
                    switch item.policy {
                    case .direct:
                        try FileManager.default.removeItem(at: url)
                        result.directCount += 1
                        result.directBytes += item.byteSize
                    case .trash:
                        var trashed: NSURL?
                        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                        result.trashedCount += 1
                        result.trashedBytes += item.byteSize
                    }
                    CleanerLog.note("OK \(item.policy.rawValue) \(item.byteSize) \(url.path)")
                } catch {
                    result.failures.append(CleanFailure(url: url,
                                                        reason: error.localizedDescription))
                    CleanerLog.note("FAIL \(item.policy.rawValue) \(url.path) :: \(error.localizedDescription)")
                }
                completed += 1
            }
            progress(CleanProgress(phase: .deleting,
                                   completed: completed,
                                   total: total))
        }

        CleanerLog.note("BATCH done direct=\(result.directCount) trashed=\(result.trashedCount) "
                        + "bytes=\(result.totalBytes) failed=\(result.failures.count)")
        return result
    }

    // MARK: - Trash

    /// True when ~/.Trash can actually be listed — Full Disk Access marker.
    static var canReadTrash: Bool {
        let path = NSHomeDirectory() + "/.Trash"
        return (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil
    }

    /// Empties ~/.Trash directly. Returns nil when every item was removed,
    /// otherwise the failures. A permission error is the caller's signal to
    /// offer the Finder fallback.
    static func emptyTrashDirectly(items: [CleanItem],
                                   progress: @escaping @Sendable (CleanProgress) -> Void)
        -> CleanResult? {
        var result = CleanResult()
        let total = items.count
        var completed = 0

        for item in items {
            if Task.isCancelled { break }
            autoreleasepool {
                let url = item.url.standardizedFileURL
                // The trash lives OUTSIDE the normal allowed roots, so the
                // check is scoped to "a direct child of ~/.Trash".
                guard url.deletingLastPathComponent().path == NSHomeDirectory() + "/.Trash" else {
                    result.failures.append(CleanFailure(url: url, reason: "不在废纸篓根目录"))
                    completed += 1
                    return
                }
                do {
                    try FileManager.default.removeItem(at: url)
                    result.directCount += 1
                    result.directBytes += item.byteSize
                    CleanerLog.note("OK trash \(item.byteSize) \(url.path)")
                } catch {
                    result.failures.append(CleanFailure(url: url,
                                                        reason: error.localizedDescription))
                    CleanerLog.note("FAIL trash \(url.path) :: \(error.localizedDescription)")
                }
                completed += 1
            }
            progress(CleanProgress(phase: .deleting, completed: completed, total: total))
        }
        return result.failures.isEmpty ? nil : result
    }

    /// Finder fallback for a Trash we cannot read (no Full Disk Access).
    /// Requires the Automation grant; -1743 is surfaced so the caller can
    /// open the guide instead of failing silently.
    enum FinderEmptyTrashResult {
        case success
        case notPermitted
        case failed(String)
    }

    @MainActor static func emptyTrashViaFinder() -> FinderEmptyTrashResult {
        let source = "tell application \"Finder\" to empty trash"
        guard let script = NSAppleScript(source: source) else {
            return .failed("无法创建 AppleScript")
        }
        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        if let error {
            let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
            CleanerLog.note("FINDER empty trash failed code=\(code) \(error[NSAppleScript.errorMessage] ?? "")")
            // -1743 = errAEEventNotPermitted
            return code == -1743 ? .notPermitted : .failed("Finder 返回错误 \(code)")
        }
        CleanerLog.note("FINDER empty trash OK")
        return .success
    }

    // MARK: - Running apps

    @MainActor static func runningBundleIdentifiers() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    /// Best-effort quit for an app that is still running before uninstall.
    @MainActor static func quitApplication(bundleIdentifier: String) {
        for app in NSWorkspace.shared.runningApplications
        where app.bundleIdentifier == bundleIdentifier {
            app.terminate()
        }
    }
}
