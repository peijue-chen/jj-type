//
//  CleanerScanner.swift
//  jj-type
//
//  Read-only scanning engine. Every function is synchronous and nonisolated so
//  the pages can run it inside a detached utility task; progress is delivered
//  through a throttled @Sendable closure. Nothing here deletes anything.
//
//  Performance rules:
//  - one enumeration per root, no repeated directory walks;
//  - `autoreleasepool` around each enumerated child (huge caches);
//  - large-file results are kept in a bounded min-heap (top 1000 by size);
//  - progress is emitted at most every 100 ms;
//  - `Task.isCancelled` is checked in every loop.
//

import CryptoKit
import Foundation

nonisolated enum CleanerScanner {

    // MARK: - Resource keys

    private static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .isRegularFileKey,
        .isSymbolicLinkKey,
        .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey,
        .fileSizeKey,
        .contentAccessDateKey,
        .contentModificationDateKey,
    ]

    private static var home: String { NSHomeDirectory() }

    // MARK: - Public scans

    static func scanSmart(progress: @escaping @Sendable (CleanProgress) -> Void) -> SmartScanResult {
        let emitter = ProgressEmitter(handler: progress)
        var groups: [CleanGroup] = []
        var warnings: [CleanWarning] = []

        // 1. User caches — one item per top-level app cache folder.
        let cachesRoot = URL(fileURLWithPath: home + "/Library/Caches", isDirectory: true)
        let cacheItems = childItems(of: cachesRoot,
                                    detail: "用户缓存",
                                    kind: .cache,
                                    policy: .direct,
                                    selected: true,
                                    emitter: emitter)
        if !cacheItems.isEmpty {
            groups.append(CleanGroup(category: .smart,
                                     title: "用户缓存",
                                     subtitle: "~/Library/Caches · 应用可重新生成的缓存",
                                     symbol: "internaldrive",
                                     items: cacheItems))
        }

        // 2. User logs.
        let logsRoot = URL(fileURLWithPath: home + "/Library/Logs", isDirectory: true)
        let logItems = childItems(of: logsRoot,
                                  detail: "用户日志",
                                  kind: .log,
                                  policy: .direct,
                                  selected: true,
                                  emitter: emitter)
        if !logItems.isEmpty {
            groups.append(CleanGroup(category: .smart,
                                     title: "日志",
                                     subtitle: "~/Library/Logs · 诊断与崩溃日志",
                                     symbol: "doc.text.magnifyingglass",
                                     items: logItems))
        }

        // 3. Xcode / simulator build artefacts.
        var xcodeItems: [CleanItem] = []
        let xcodePaths: [(path: String, label: String, hint: String)] = [
            (home + "/Library/Developer/Xcode/DerivedData", "Xcode 派生数据",
             "Xcode 编译中间产物，下次构建会自动重建"),
            (home + "/Library/Developer/Xcode/iOS DeviceSupport", "iOS 设备支持文件",
             "调试真机时生成，可让 Xcode 重新生成"),
            (home + "/Library/Developer/CoreSimulator/Caches", "模拟器缓存",
             "模拟器的临时缓存，可安全删除"),
        ]
        for entry in xcodePaths {
            let url = URL(fileURLWithPath: entry.path, isDirectory: true)
            guard FileManager.default.fileExists(atPath: entry.path) else { continue }
            let size = allocatedSize(of: url)
            emitter.bump(path: entry.path, bytes: size)
            guard size > 0 else { continue }
            xcodeItems.append(CleanItem(url: url,
                                        displayName: entry.label,
                                        detail: abbreviate(entry.path),
                                        byteSize: size,
                                        isDirectory: true,
                                        policy: .direct,
                                        kind: .cache,
                                        hint: entry.hint,
                                        isSelected: true))
        }
        if !xcodeItems.isEmpty {
            groups.append(CleanGroup(category: .smart,
                                     title: "Xcode 与模拟器",
                                     subtitle: "可重新生成的构建产物与设备支持文件",
                                     symbol: "hammer.fill",
                                     items: xcodeItems))
        }

        // 4. Old iOS backups — user data, never selected by default.
        let backupsRoot = URL(fileURLWithPath: home + "/Library/Application Support/MobileSync/Backup",
                              isDirectory: true)
        let backupItems = childItems(of: backupsRoot,
                                     detail: "iOS 备份",
                                     kind: .folder,
                                     policy: .trash,
                                     selected: false,
                                     emitter: emitter)
        if !backupItems.isEmpty {
            groups.append(CleanGroup(category: .smart,
                                     title: "iOS 备份",
                                     subtitle: "~/Library/Application Support/MobileSync/Backup",
                                     symbol: "iphone",
                                     items: backupItems))
        }

        // 5. Trash — shown here for a complete picture, but the dedicated page
        //    owns the "empty" action.
        let trashRoot = URL(fileURLWithPath: home + "/.Trash", isDirectory: true)
        let trashItems = childItems(of: trashRoot,
                                    detail: "废纸篓",
                                    kind: .other,
                                    policy: .direct,
                                    selected: false,
                                    emitter: emitter)
        if !trashItems.isEmpty {
            groups.append(CleanGroup(category: .smart,
                                     title: "废纸篓",
                                     subtitle: "~/.Trash · 清空后不可恢复",
                                     symbol: "trash",
                                     items: trashItems))
        } else if !FileManager.default.isReadableFile(atPath: trashRoot.path) {
            warnings.append(CleanWarning(
                title: "无法读取废纸篓",
                message: "读取 ~/.Trash 需要「完全磁盘访问权限」。可在「废纸篓」页查看引导。",
                needsFullDiskAccess: true))
        }

        warnings.append(CleanWarning(
            title: "系统级缓存未包含",
            message: "清理 /Library/Caches 需要管理员权限，本工具不会请求提权，因此未纳入扫描。"))

        emitter.finish()
        return SmartScanResult(groups: groups, warnings: warnings)
    }

    /// Roadmap decision: the traversal is the system enumerator (URLs, package
    /// skipping, symlink handling are all correct by construction) while the
    /// per-item size uses the fast allocation lookup. Home directories here
    /// hold millions of entries inside ~/Library, so the scan must stay
    /// cancellable and must never build a full in-memory list.
    static func scanLargeFiles(minSize: Int64,
                               olderThan: Date?,
                               progress: @escaping @Sendable (CleanProgress) -> Void)
        -> LargeFilesScanResult {
        let emitter = ProgressEmitter(handler: progress)
        let root = URL(fileURLWithPath: home, isDirectory: true)
        let skipped = skippedLargeFileRoots()
        var heap = BoundedSizeHeap(capacity: 1000)
        var scanned = 0
        let started = Date()

        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(fastKeys),
            options: [.skipsPackageDescendants],
            errorHandler: { _, _ in true }
        ) else {
            emitter.finish()
            return LargeFilesScanResult(items: [], truncated: false, scannedCount: 0)
        }

        while let child = enumerator.nextObject() as? URL {
            if Task.isCancelled { break }
            autoreleasepool {
                let path = child.path
                if skipped.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                    enumerator.skipDescendants()
                    return
                }
                guard let values = try? child.resourceValues(forKeys: fastKeys) else { return }
                if values.isSymbolicLink == true {
                    // Never skipDescendants() on a symlink: it is not a
                    // directory, and the pending skip swallows the NEXT real
                    // directory's children.
                    return
                }
                guard values.isRegularFile == true else { return }
                scanned += 1
                let size = Int64(values.totalFileAllocatedSize
                                 ?? values.fileAllocatedSize
                                 ?? values.fileSize
                                 ?? 0)
                guard size >= minSize else {
                    if scanned % 500 == 0 { emitter.count(path: path) }
                    return
                }
                // Access time is only fetched for files that already passed
                // the size filter — it is the expensive key on APFS.
                var accessed = values.contentAccessDate
                if olderThan != nil && accessed == nil {
                    accessed = (try? child.resourceValues(
                        forKeys: [.contentAccessDateKey]))?.contentAccessDate
                }
                if let olderThan, let accessed, accessed > olderThan {
                    emitter.count(path: path)
                    return
                }
                heap.insert(size: size, url: child, access: accessed)
                emitter.bump(path: path, bytes: size)
            }
        }

        CleanerLog.note("largeFiles scanned=\(scanned) kept=\(heap.totalMatches) "
                        + "cancelled=\(Task.isCancelled) minSize=\(minSize) "
                        + "elapsed=\(String(format: "%.1f", Date().timeIntervalSince(started)))s")

        let items = heap.sortedDescending().map { entry in
            CleanItem(url: entry.url,
                      displayName: entry.url.lastPathComponent,
                      detail: abbreviate(entry.url.deletingLastPathComponent().path),
                      byteSize: entry.size,
                      isDirectory: false,
                      lastAccess: entry.access,
                      policy: .trash,
                      hint: folderHint(forLargeFile: entry.url),
                      isSelected: false)
        }
        emitter.finish()
        return LargeFilesScanResult(items: items,
                                    truncated: heap.totalMatches > heap.capacity,
                                    scannedCount: scanned)
    }

    // MARK: - Duplicates

    private static let duplicatePartialBytes: Int64 = 64 * 1024
    private static let duplicateHashWorkers = 4
    private static let duplicateMaxGroups = 300
    /// Dependency / build folders hold tens of thousands of identical files
    /// that belong to their project; deleting one copy breaks that project,
    /// so the duplicate sweep never looks inside them.
    private static let duplicateSkipDirectoryNames: Set<String> = [
        "node_modules", "Pods", "Carthage", "DerivedData", "bower_components",
    ]

    private struct DuplicateEntry {
        let url: URL
        let size: Int64
        let modification: Date?
        let access: Date?
    }

    private struct DuplicateHashKey: Hashable {
        let size: Int64
        let digest: String
    }

    private static let duplicateFastKeys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .isRegularFileKey,
        .isSymbolicLinkKey,
        .fileSizeKey,
    ]

    private static let duplicateMetaKeys: Set<URLResourceKey> = [
        .contentModificationDateKey,
        .contentAccessDateKey,
    ]

    /// Byte-identical duplicate finder. Stage 1 groups regular files by size;
    /// stage 2 hashes the first 64 KB of every size collision; stage 3 hashes
    /// the whole file only for files that survived the prefix check, so a file
    /// is reported only when its FULL content matches (two videos sharing a
    /// container header are never called duplicates). The home Library, hidden
    /// paths, packages and dependency folders are skipped — they are app
    /// resources or project files, not user duplicates.
    static func scanDuplicates(minSize: Int64,
                               progress: @escaping @Sendable (CleanProgress) -> Void)
        -> DuplicatesScanResult {
        let empty = DuplicatesScanResult(groups: [], totalGroups: 0, totalReclaimable: 0,
                                         truncated: false, scannedCount: 0)
        let emitter = ProgressEmitter(handler: progress)
        let started = Date()
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        let libraryRoot = home + "/Library"
        let skippedRoots = skippedLargeFileRoots()

        guard let enumerator = FileManager.default.enumerator(
            at: homeURL,
            includingPropertiesForKeys: Array(duplicateFastKeys),
            options: [.skipsPackageDescendants, .skipsHiddenFiles],
            errorHandler: { _, _ in true }
        ) else {
            emitter.finish()
            return empty
        }

        var scanned = 0
        var bySize: [Int64: [DuplicateEntry]] = [:]

        while let child = enumerator.nextObject() as? URL {
            if Task.isCancelled { break }
            autoreleasepool {
                let path = child.path
                if path == libraryRoot || path.hasPrefix(libraryRoot + "/") {
                    enumerator.skipDescendants()
                    return
                }
                if skippedRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                    enumerator.skipDescendants()
                    return
                }
                guard let fast = try? child.resourceValues(forKeys: duplicateFastKeys) else {
                    return
                }
                if fast.isSymbolicLink == true {
                    // NO skipDescendants() here: a symlink is not a directory,
                    // and the pending skip it leaves behind swallows the NEXT
                    // real directory's children (observed: Desktop/sub/b.txt
                    // vanished after a symlink sibling was rejected).
                    return
                }
                if fast.isDirectory == true {
                    if duplicateSkipDirectoryNames.contains(child.lastPathComponent) {
                        enumerator.skipDescendants()
                    }
                    return
                }
                guard fast.isRegularFile == true else { return }
                let size = Int64(fast.fileSize ?? 0)
                guard size >= minSize else { return }
                scanned += 1
                // Access/modification dates are the expensive keys on APFS —
                // only fetched for files that already cleared the size floor.
                guard let meta = try? child.resourceValues(forKeys: duplicateMetaKeys) else {
                    return
                }
                bySize[size, default: []].append(
                    DuplicateEntry(url: child,
                                   size: size,
                                   modification: meta.contentModificationDate,
                                   access: meta.contentAccessDate))
                emitter.count(path: path)
            }
        }

        guard !Task.isCancelled else {
            emitter.finish()
            return empty
        }

        // Only sizes shared by two or more files can ever be duplicates.
        let candidates = bySize.values.filter { $0.count >= 2 }.flatMap { $0 }
        guard !candidates.isEmpty else {
            emitter.finish()
            CleanerLog.note("duplicates scanned=\(scanned) candidates=0 groups=0")
            return DuplicatesScanResult(groups: [], totalGroups: 0, totalReclaimable: 0,
                                        truncated: false, scannedCount: scanned)
        }

        let partialKeys = hashInParallel(entries: candidates, emitter: emitter, partial: true)
        guard !Task.isCancelled else {
            emitter.finish()
            return empty
        }

        var partialGroups: [DuplicateHashKey: [Int]] = [:]
        for (index, entry) in candidates.enumerated() {
            guard let digest = partialKeys[index] else { continue }
            partialGroups[DuplicateHashKey(size: entry.size, digest: digest), default: []]
                .append(index)
        }
        let promoted = partialGroups.values.filter { $0.count >= 2 }.flatMap { $0 }
            .map { candidates[$0] }
        guard !promoted.isEmpty else {
            emitter.finish()
            CleanerLog.note("duplicates scanned=\(scanned) candidates=\(candidates.count) groups=0")
            return DuplicatesScanResult(groups: [], totalGroups: 0, totalReclaimable: 0,
                                        truncated: false, scannedCount: scanned)
        }

        let fullKeys = hashInParallel(entries: promoted, emitter: emitter, partial: false)
        guard !Task.isCancelled else {
            emitter.finish()
            return empty
        }

        var fullGroups: [DuplicateHashKey: [DuplicateEntry]] = [:]
        for (index, entry) in promoted.enumerated() {
            guard let digest = fullKeys[index] else { continue }
            fullGroups[DuplicateHashKey(size: entry.size, digest: digest), default: []]
                .append(entry)
        }

        var groups: [DuplicateGroup] = []
        var totalReclaimable: Int64 = 0
        for files in fullGroups.values where files.count >= 2 {
            totalReclaimable += Int64(files.count - 1) * files[0].size
            groups.append(makeDuplicateGroup(files))
        }
        groups.sort { lhs, rhs in
            if lhs.reclaimableIfKeepOne != rhs.reclaimableIfKeepOne {
                return lhs.reclaimableIfKeepOne > rhs.reclaimableIfKeepOne
            }
            if lhs.byteSize != rhs.byteSize { return lhs.byteSize > rhs.byteSize }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        let totalGroups = groups.count
        let truncated = groups.count > duplicateMaxGroups
        if truncated { groups = Array(groups.prefix(duplicateMaxGroups)) }

        emitter.finish()
        CleanerLog.note("duplicates scanned=\(scanned) candidates=\(candidates.count) "
                        + "promoted=\(promoted.count) groups=\(totalGroups) "
                        + "reclaimable=\(totalReclaimable) cancelled=\(Task.isCancelled) "
                        + "minSize=\(minSize) "
                        + "elapsed=\(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        return DuplicatesScanResult(groups: groups,
                                    totalGroups: totalGroups,
                                    totalReclaimable: totalReclaimable,
                                    truncated: truncated,
                                    scannedCount: scanned)
    }

    /// Runs `sha256Hex` over a fixed pool of workers (not one task per file —
    /// thousands of tiny concurrent reads thrash the disk) and records
    /// progress for every file that finishes.
    private static func hashInParallel(entries: [DuplicateEntry],
                                       emitter: ProgressEmitter,
                                       partial: Bool) -> [String?] {
        guard !entries.isEmpty else { return [] }
        let lock = NSLock()
        var results = [String?](repeating: nil, count: entries.count)
        let maxWorkers = min(duplicateHashWorkers,
                             max(1, ProcessInfo.processInfo.activeProcessorCount))
        let workerCount = min(entries.count, maxWorkers)

        DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
            var index = worker
            while index < entries.count {
                if Task.isCancelled { break }
                autoreleasepool {
                    let entry = entries[index]
                    let digest: String?
                    if partial {
                        let limit = Int(min(entry.size, duplicatePartialBytes))
                        digest = sha256Hex(of: entry.url, limit: limit)
                    } else {
                        digest = sha256Hex(of: entry.url)
                    }
                    if let digest {
                        lock.lock()
                        results[index] = digest
                        lock.unlock()
                    }
                    emitter.bump(path: entry.url.path)
                }
                index += workerCount
            }
        }
        return results
    }

    /// Streaming SHA-256 so multi-GB videos never load into memory. `limit`
    /// hashes only the first N bytes (the cheap prefix filter).
    private static func sha256Hex(of url: URL, limit: Int? = nil) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining = limit ?? Int.max
        while remaining > 0 {
            if Task.isCancelled { return nil }
            let chunk = min(remaining, 1024 * 1024)
            guard let data = try? handle.read(upToCount: chunk), !data.isEmpty else { break }
            hasher.update(data: data)
            remaining -= data.count
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Builds one duplicate group. The oldest modification date is the
    /// recommended copy to keep (ties break on the path so results stay
    /// deterministic); every other copy starts checked for the Trash.
    private static func makeDuplicateGroup(_ files: [DuplicateEntry]) -> DuplicateGroup {
        let sorted = files.sorted { lhs, rhs in
            let left = lhs.modification ?? .distantFuture
            let right = rhs.modification ?? .distantFuture
            if left != right { return left < right }
            return lhs.url.path < rhs.url.path
        }
        let items = sorted.enumerated().map { index, entry -> CleanItem in
            let folder = abbreviate(entry.url.deletingLastPathComponent().path)
            let isRecommendedKeep = index == 0
            return CleanItem(url: entry.url,
                             displayName: entry.url.lastPathComponent,
                             detail: isRecommendedKeep ? "推荐保留" : "重复副本",
                             byteSize: entry.size,
                             isDirectory: false,
                             lastAccess: entry.access,
                             policy: .trash,
                             hint: (isRecommendedKeep ? "推荐保留（最早修改） · " : "") + folder,
                             isSelected: !isRecommendedKeep)
        }
        return DuplicateGroup(byteSize: files.first?.size ?? 0, items: items)
    }

    static func scanApplications(runningBundleIDs: Set<String>,
                                 progress: @escaping @Sendable (CleanProgress) -> Void)
        -> UninstallerScanResult {
        let emitter = ProgressEmitter(handler: progress)
        var warnings: [CleanWarning] = []
        let roots = ["/Applications", home + "/Applications"]

        // 1. Collect the bundles (cheap: one directory read per root).
        var found: [(url: URL, bundleID: String?, name: String, version: String?)] = []
        for root in roots {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles]
            ) else {
                if root == "/Applications" {
                    warnings.append(CleanWarning(
                        title: "无法读取 /Applications",
                        message: "请检查磁盘权限后重试。"))
                }
                continue
            }

            for child in children where child.pathExtension.lowercased() == "app" {
                autoreleasepool {
                    // A Finder ALIAS named *.app (or a symlink) is not a
                    // bundle: `Bundle(url:)` still returns partial metadata,
                    // so it used to be listed as a 4 KB "app" with a blank
                    // icon. Only real directories qualify.
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey,
                                                                   .isSymbolicLinkKey])
                    guard values?.isDirectory == true, values?.isSymbolicLink != true else { return }
                    let bundle = Bundle(url: child)
                    let name = (bundle?.infoDictionary?["CFBundleName"] as? String)
                        ?? child.deletingPathExtension().lastPathComponent
                    found.append((child,
                                  bundle?.bundleIdentifier,
                                  name,
                                  bundle?.infoDictionary?["CFBundleShortVersionString"] as? String))
                }
            }
        }

        // 2. Locate the leftover files (cheap: exact bundle-id paths).
        //    Concurrent writes into ONE Array are not safe (the buffer's
        //    refcount is not atomic) — same discipline as the size phase.
        let entries = found
        var candidates = [[CleanItem]](repeating: [], count: entries.count)
        let candidateLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: entries.count) { index in
            autoreleasepool {
                let items = relatedCandidates(bundleID: entries[index].bundleID,
                                              appName: entries[index].name)
                candidateLock.lock()
                candidates[index] = items
                candidateLock.unlock()
            }
        }

        // 3. Size everything IN PARALLEL — app bundles AND their leftovers.
        //    This used to run per-app inside one concurrentPerform iteration,
        //    so ONE giant app (a 20 GB Adobe folder, Xcode) bounded the wall
        //    clock and the list took ~30 s. Walking the ~120 GB of
        //    `~/Library/Application Support/<bid>` leftovers serially was even
        //    worse (measured 25.8 s alone). Flat tasks keep every core busy.
        struct Job {
            let appIndex: Int
            let isApp: Bool
            let url: URL
        }
        var jobs: [Job] = []
        for (index, entry) in entries.enumerated() {
            jobs.append(Job(appIndex: index, isApp: true, url: entry.url))
            for item in candidates[index] {
                jobs.append(Job(appIndex: index, isApp: false, url: item.url))
            }
        }
        let lock = NSLock()
        var sizes = [Int64](repeating: 0, count: entries.count)
        var related = [[CleanItem]](repeating: [], count: entries.count)
        let jobList = jobs
        var jobBytes = [Int64](repeating: 0, count: jobList.count)
        // Progress starts with the FIRST bundle: concurrent walks all begin
        // at once, so one emit per app keeps the footer (and the cancel
        // affordance) alive from the first second — the emitter itself stays
        // off the worker threads (it is not Sendable).
        for job in jobList where job.isApp { emitter.bump(path: job.url.path, bytes: 0) }
        DispatchQueue.concurrentPerform(iterations: jobList.count) { index in
            autoreleasepool {
                let job = jobList[index]
                let size = job.isApp
                    ? allocatedSize(of: job.url)
                    : (job.url.hasDirectoryPath || isDirectory(job.url)
                       ? allocatedSize(of: job.url) : fileSize(of: job.url))
                lock.lock(); jobBytes[index] = size; lock.unlock()
            }
        }
        // Rebuild the leftover items with their real sizes (CleanItem carries
        // `byteSize` as a let, so the sized copy is constructed here).
        for (index, job) in jobList.enumerated() {
            let size = jobBytes[index]
            guard size > 0 else { continue }
            if job.isApp {
                sizes[job.appIndex] = size
            } else {
                related[job.appIndex].append(CleanItem(url: job.url,
                                                       displayName: job.url.lastPathComponent,
                                                       detail: "关联文件",
                                                       byteSize: size,
                                                       isDirectory: isDirectory(job.url),
                                                       policy: .trash,
                                                       kind: .cache,
                                                       hint: relatedHint(for: job.url.path),
                                                       isSelected: true))
            }
        }

        // 4. Assemble serially (progress + running-state).
        var apps: [CleanApp] = []
        for (index, entry) in entries.enumerated() {
            let running = entry.bundleID.map { runningBundleIDs.contains($0) } ?? false
            apps.append(CleanApp(url: entry.url,
                                 bundleIdentifier: entry.bundleID,
                                 name: entry.name,
                                 version: entry.version,
                                 byteSize: sizes[index],
                                 relatedItems: related[index],
                                 isRunning: running))
            emitter.bump(path: entry.url.path, bytes: sizes[index])
        }

        apps.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        emitter.finish()
        return UninstallerScanResult(apps: apps, warnings: warnings)
    }

    static func scanPrivacy(runningBundleIDs: Set<String>,
                            progress: @escaping @Sendable (CleanProgress) -> Void)
        -> PrivacyScanResult {
        let emitter = ProgressEmitter(handler: progress)
        var groups: [CleanGroup] = []
        var warnings: [CleanWarning] = []

        // Safari — history needs Full Disk Access on modern macOS.
        let safariRoot = home + "/Library/Safari"
        var safariItems: [CleanItem] = []
        let historyPath = safariRoot + "/History.db"
        if FileManager.default.fileExists(atPath: historyPath) {
            if FileManager.default.isReadableFile(atPath: historyPath) {
                for suffix in ["", "-wal", "-shm"] {
                    let path = historyPath + suffix
                    guard FileManager.default.fileExists(atPath: path) else { continue }
                    let url = URL(fileURLWithPath: path)
                    safariItems.append(CleanItem(url: url,
                                                 displayName: "历史记录" + (suffix.isEmpty ? "" : "（\(suffix.dropFirst()))"),
                                                 detail: "删除后不可恢复",
                                                 byteSize: fileSize(of: url),
                                                 policy: .direct,
                                                 allowSensitive: true,
                                                 kind: .database,
                                                 hint: "浏览记录数据库，删除后无法找回",
                                                 isSelected: false))
                }
            } else {
                warnings.append(CleanWarning(
                    title: "无法读取 Safari 历史记录",
                    message: "需要「完全磁盘访问权限」才能清理 Safari 历史。",
                    needsFullDiskAccess: true))
            }
        }
        let safariCache = URL(fileURLWithPath: home + "/Library/Caches/com.apple.Safari",
                              isDirectory: true)
        if FileManager.default.fileExists(atPath: safariCache.path) {
            let size = allocatedSize(of: safariCache)
            emitter.bump(path: safariCache.path, bytes: size)
            if size > 0 {
                safariItems.append(CleanItem(url: safariCache,
                                             displayName: "缓存",
                                             detail: "Safari 缓存",
                                             byteSize: size,
                                             isDirectory: true,
                                             policy: .direct,
                                             kind: .cache,
                                             hint: "网页图片与脚本缓存，删除后访问时重新下载",
                                             isSelected: true))
            }
        }
        if !safariItems.isEmpty {
            groups.append(CleanGroup(category: .privacy,
                                     title: "Safari",
                                     subtitle: "缓存默认勾选；历史记录删除后不可恢复",
                                     symbol: "safari.fill",
                                     items: safariItems))
        }

        // Chromium-family browsers share the same profile layout.
        let chromium: [(name: String, root: String, bundleID: String, symbol: String)] = [
            ("Google Chrome", home + "/Library/Application Support/Google/Chrome",
             "com.google.Chrome", "globe"),
            ("Microsoft Edge", home + "/Library/Application Support/Microsoft Edge",
             "com.microsoft.edgemac", "globe"),
        ]
        for browser in chromium {
            let items = chromiumItems(root: browser.root, emitter: emitter)
            guard !items.isEmpty else { continue }
            if runningBundleIDs.contains(browser.bundleID) {
                warnings.append(CleanWarning(
                    title: "\(browser.name) 正在运行",
                    message: "建议先退出浏览器再清理历史记录，否则可能被重新写入。"))
            }
            groups.append(CleanGroup(category: .privacy,
                                     title: browser.name,
                                     subtitle: "缓存默认勾选；历史记录删除后不可恢复",
                                     symbol: browser.symbol,
                                     items: items))
        }

        // Firefox.
        let firefoxRoot = home + "/Library/Application Support/Firefox/Profiles"
        let firefoxItems = firefoxItems(root: firefoxRoot, emitter: emitter)
        if !firefoxItems.isEmpty {
            if runningBundleIDs.contains("org.mozilla.firefox") {
                warnings.append(CleanWarning(
                    title: "Firefox 正在运行",
                    message: "建议先退出浏览器再清理历史记录，否则可能被重新写入。"))
            }
            groups.append(CleanGroup(category: .privacy,
                                     title: "Firefox",
                                     subtitle: "缓存默认勾选；历史记录删除后不可恢复",
                                     symbol: "flame.fill",
                                     items: firefoxItems))
        }

        emitter.finish()
        return PrivacyScanResult(groups: groups, warnings: warnings)
    }

    static func scanTrash(progress: @escaping @Sendable (CleanProgress) -> Void) -> TrashScanResult {
        let emitter = ProgressEmitter(handler: progress)
        let root = URL(fileURLWithPath: home + "/.Trash", isDirectory: true)
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            emitter.finish()
            return TrashScanResult(items: [], permissionDenied: true)
        }

        var items: [CleanItem] = []
        for child in children {
            if Task.isCancelled { break }
            autoreleasepool {
                let values = try? child.resourceValues(forKeys: resourceKeys)
                let isDirectory = values?.isDirectory == true
                let size = isDirectory ? allocatedSize(of: child) : fileSize(of: child)
                items.append(CleanItem(url: child,
                                       displayName: child.lastPathComponent,
                                       detail: isDirectory ? "文件夹" : "文件",
                                       byteSize: size,
                                       isDirectory: isDirectory,
                                       lastAccess: values?.contentModificationDate,
                                       policy: .direct,
                                       hint: "已移到废纸篓，清空后无法恢复",
                                       isSelected: true))
                emitter.bump(path: child.path, bytes: size)
            }
        }
        items.sort { $0.byteSize > $1.byteSize }
        emitter.finish()
        return TrashScanResult(items: items, permissionDenied: false)
    }

    /// Resource keys for the large-file sweep: existence/type plus the
    /// allocation size. Kept separate from `resourceKeys` (which also asks for
    /// access dates) so the hot path never triggers extra stat work.
    private static let fastKeys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .isRegularFileKey,
        .isSymbolicLinkKey,
        .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey,
        .fileSizeKey,
        .contentAccessDateKey,
    ]

    // MARK: - Size helpers

    /// Recursive allocated size. Symlinks are never followed; package
    /// descendants ARE included (an .app bundle must report its real size).
    static func allocatedSize(of url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: resourceKeys) else { return 0 }
        if values.isSymbolicLink == true { return 0 }
        if values.isRegularFile == true {
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
        }
        guard values.isDirectory == true else { return 0 }

        var total: Int64 = 0
        // ONE getattrlist per entry: `resourceValues` is 3x faster than the
        // `fileExists` + `attributesOfItem` pair this used to call, and it
        // reports ALLOCATED size (what the disk really uses).
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(sizeKeys),
            options: [],
            errorHandler: { _, _ in true }
        ) else { return 0 }

        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(forKeys: sizeKeys) else { continue }
            guard values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize
                           ?? values.fileAllocatedSize
                           ?? values.fileSize ?? 0)
        }
        return total
    }

    /// Keys used by `allocatedSize` — kept apart from `resourceKeys` so the
    /// size walk does not pay for access/modification dates it never reads.
    private static let sizeKeys: Set<URLResourceKey> = [
        .isRegularFileKey,
        .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey,
        .fileSizeKey,
    ]

    static func fileSize(of url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: resourceKeys) else { return 0 }
        return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
    }

    // MARK: - Private helpers

    private static func childItems(of root: URL,
                                   detail: String,
                                   hint: String? = nil,
                                   kind: CleanItemKind? = nil,
                                   policy: DeletePolicy,
                                   selected: Bool,
                                   emitter: ProgressEmitter) -> [CleanItem] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else { return [] }

        // 1. Cheap pass: which children qualify (and their dates).
        var candidates: [(url: URL, isDirectory: Bool, accessed: Date?)] = []
        for child in children {
            if Task.isCancelled { break }
            autoreleasepool {
                guard let values = try? child.resourceValues(forKeys: resourceKeys) else { return }
                if values.isSymbolicLink == true { return }
                candidates.append((child,
                                   values.isDirectory == true,
                                   values.contentAccessDate ?? values.contentModificationDate))
            }
        }

        // 2. Expensive pass IN PARALLEL: walking ~100 cache folders serially
        //    took 10+ seconds for a few tens of GB (the old serial loop only
        //    looked instant because directory sizes were all computed as 0).
        let lock = NSLock()
        var sizes = [Int64](repeating: 0, count: candidates.count)
        let entries = candidates
        DispatchQueue.concurrentPerform(iterations: entries.count) { index in
            autoreleasepool {
                let entry = entries[index]
                let size = entry.isDirectory ? allocatedSize(of: entry.url)
                                             : fileSize(of: entry.url)
                lock.lock()
                sizes[index] = size
                lock.unlock()
            }
        }

        // 3. Assemble + emit progress serially.
        var items: [CleanItem] = []
        for (index, entry) in entries.enumerated() {
            let size = sizes[index]
            guard size > 0 else { continue }
            items.append(CleanItem(url: entry.url,
                                   displayName: entry.url.lastPathComponent,
                                   detail: detail,
                                   byteSize: size,
                                   isDirectory: entry.isDirectory,
                                   lastAccess: entry.accessed,
                                   policy: policy,
                                   kind: kind,
                                   hint: hint,
                                   isSelected: selected))
            emitter.bump(path: entry.url.path, bytes: size)
        }
        items.sort { $0.byteSize > $1.byteSize }
        // ~/Library/Caches is itself a protected root, so its children need the
        // 4-segment allowance (Caches/<id> is where the size actually lives).
        return items
    }

    /// Large files: explain the usual culprits by file name/extension.
    private static func folderHint(forLargeFile url: URL) -> String? {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".dmg") || name.hasSuffix(".iso") {
            return "安装镜像，安装完成后通常不再需要"
        }
        if name.hasSuffix(".raw") || name.hasSuffix(".qcow2") || name.hasSuffix(".vmdk") {
            return "虚拟机磁盘镜像，请确认虚拟机仍在使用"
        }
        if name.hasSuffix(".mov") || name.hasSuffix(".mp4") {
            return "视频文件，删除后无法恢复"
        }
        if url.path.contains("/Downloads/") {
            return "下载目录中的文件，请确认是否还需要"
        }
        if url.path.contains("/Library/Developer/") {
            return "开发工具生成的文件，通常可重新生成"
        }
        if url.path.contains("/Movies/") || url.path.contains("/Pictures/") {
            return "个人媒体文件，删除前请确认已备份"
        }
        return nil
    }

    /// Files an app leaves behind, matched by bundle id only. A name-based
    /// match would happily delete another app's folder that happens to share
    /// a display name.
    /// Existence check only — no sizes. Sizing happens later, in the flat
    /// parallel job list (walking these folders serially cost 25 s).
    private static func relatedCandidates(bundleID: String?, appName: String?) -> [CleanItem] {
        guard let bundleID, !bundleID.isEmpty else { return [] }
        let candidates: [(path: String, isDirectory: Bool)] = [
            (home + "/Library/Application Support/\(bundleID)", true),
            (home + "/Library/Caches/\(bundleID)", true),
            (home + "/Library/Preferences/\(bundleID).plist", false),
            (home + "/Library/Logs/\(appName ?? bundleID)", true),
            (home + "/Library/Logs/\(bundleID)", true),
            (home + "/Library/Saved Application State/\(bundleID).savedState", true),
            (home + "/Library/Containers/\(bundleID)", true),
            (home + "/Library/LaunchAgents/\(bundleID).plist", false),
            (home + "/Library/HTTPStorages/\(bundleID)", true),
            (home + "/Library/WebKit/\(bundleID)", true),
        ]

        var seen = Set<String>()
        var items: [CleanItem] = []
        for candidate in candidates {
            guard seen.insert(candidate.path).inserted else { continue }
            guard FileManager.default.fileExists(atPath: candidate.path) else { continue }
            let url = URL(fileURLWithPath: candidate.path, isDirectory: candidate.isDirectory)
            items.append(CleanItem(url: url,
                                   displayName: url.lastPathComponent,
                                   detail: abbreviate(candidate.path),
                                   byteSize: 0,
                                   isDirectory: candidate.isDirectory,
                                   policy: .trash,
                                   kind: .cache,
                                   hint: relatedHint(for: candidate.path),
                                   isSelected: true))
        }
        return items
    }

    /// `resourceValues`-based directory test (no extra stat beyond the one
    /// `allocatedSize` already performs for files).
    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// What an app-related leftover is, keyed by its Library subfolder.
    private static func relatedHint(for path: String) -> String {
        let library = home + "/Library/"
        guard path.hasPrefix(library) else { return "应用关联数据" }
        let subfolder = path.dropFirst(library.count).split(separator: "/").first.map(String.init)
        switch subfolder {
        case "Application Support": return "应用的用户数据，卸载后不再需要"
        case "Caches": return "应用缓存，删除后自动重建"
        case "Preferences": return "应用的偏好设置文件"
        case "Logs": return "应用的运行日志"
        case "Saved Application State": return "窗口状态存档"
        case "Containers": return "应用的沙盒数据，卸载后不再需要"
        case "LaunchAgents": return "开机自启项，卸载后应一并删除"
        case "HTTPStorages", "WebKit": return "应用内网页缓存"
        default: return "应用关联数据"
        }
    }

    private static func chromiumItems(root: String, emitter: ProgressEmitter) -> [CleanItem] {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        guard let profiles = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var items: [CleanItem] = []
        for profile in profiles {
            guard (try? profile.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { continue }
            let profileName = profile.lastPathComponent

            let history = profile.appendingPathComponent("History")
            if FileManager.default.fileExists(atPath: history.path) {
                items.append(CleanItem(url: history,
                                       displayName: "历史记录 · \(profileName)",
                                       detail: "删除后不可恢复",
                                       byteSize: fileSize(of: history),
                                       policy: .direct,
                                       allowSensitive: true,
                                       kind: .database,
                                       hint: "浏览记录数据库，删除后无法找回",
                                       isSelected: false))
            }

            for cacheName in ["Cache", "Code Cache", "GPUCache"] {
                let cache = profile.appendingPathComponent(cacheName, isDirectory: true)
                guard FileManager.default.fileExists(atPath: cache.path) else { continue }
                let size = allocatedSize(of: cache)
                emitter.bump(path: cache.path, bytes: size)
                guard size > 0 else { continue }
                items.append(CleanItem(url: cache,
                                       displayName: "\(cacheName) · \(profileName)",
                                       detail: "浏览器缓存",
                                       byteSize: size,
                                       isDirectory: true,
                                       policy: .direct,
                                       kind: .cache,
                                       hint: "网页资源缓存，删除后访问时重新下载",
                                       isSelected: true))
            }
        }
        return items
    }

    private static func firefoxItems(root: String, emitter: ProgressEmitter) -> [CleanItem] {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        guard let profiles = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var items: [CleanItem] = []
        for profile in profiles {
            guard (try? profile.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { continue }
            let profileName = profile.lastPathComponent

            let places = profile.appendingPathComponent("places.sqlite")
            if FileManager.default.fileExists(atPath: places.path) {
                items.append(CleanItem(url: places,
                                       displayName: "历史记录 · \(profileName)",
                                       detail: "删除后不可恢复",
                                       byteSize: fileSize(of: places),
                                       policy: .direct,
                                       allowSensitive: true,
                                       kind: .database,
                                       hint: "浏览记录数据库，删除后无法找回",
                                       isSelected: false))
            }

            let cache = profile.appendingPathComponent("cache2", isDirectory: true)
            if FileManager.default.fileExists(atPath: cache.path) {
                let size = allocatedSize(of: cache)
                emitter.bump(path: cache.path, bytes: size)
                if size > 0 {
                    items.append(CleanItem(url: cache,
                                           displayName: "缓存 · \(profileName)",
                                           detail: "浏览器缓存",
                                           byteSize: size,
                                           isDirectory: true,
                                           policy: .direct,
                                           kind: .cache,
                                           hint: "网页资源缓存，删除后访问时重新下载",
                                           isSelected: true))
                }
            }
        }
        return items
    }

    /// Directories already covered by the smart scan — the large-file scan
    /// must not count or offer them again. Virtual-machine images and
    /// simulator data are deliberately NOT skipped: they are the largest
    /// users of disk space and the scan's whole point is to surface them,
    /// with the size shown once.
    private static func skippedLargeFileRoots() -> [String] {
        [
            home + "/Library/Caches",
            home + "/Library/Logs",
            home + "/Library/Developer/Xcode/DerivedData",
            home + "/Library/Developer/CoreSimulator/Caches",
            home + "/Library/Application Support/MobileSync",
            home + "/Library/Application Support/JJType",
            home + "/.Trash",
        ]
    }

    static func abbreviate(_ path: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

// MARK: - Progress emitter

/// Throttles progress to 10 Hz so a 200k-file scan cannot flood the main
/// thread with UI updates.
/// All mutable state is guarded by `lock`, so cross-thread use is safe.
nonisolated private final class ProgressEmitter: @unchecked Sendable {
    private let handler: @Sendable (CleanProgress) -> Void
    /// The duplicate finder hashes on several worker threads at once; every
    /// other scan calls from one thread, so the lock is uncontended there.
    private let lock = NSLock()
    private var lastEmit = Date.distantPast
    private var scanned = 0
    private var bytes: Int64 = 0

    init(handler: @escaping @Sendable (CleanProgress) -> Void) {
        self.handler = handler
    }

    func count(path: String) {
        lock.lock()
        defer { lock.unlock() }
        scanned += 1
        emitIfNeeded(path: path)
    }

    func addFoundBytes(_ delta: Int64) {
        lock.lock()
        defer { lock.unlock() }
        bytes += delta
    }

    func bump(path: String, bytes delta: Int64 = 0) {
        lock.lock()
        defer { lock.unlock() }
        scanned += 1
        bytes += delta
        emitIfNeeded(path: path)
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        handler(CleanProgress(phase: .scanning,
                              scannedCount: scanned,
                              foundBytes: bytes,
                              currentPath: ""))
    }

    private func emitIfNeeded(path: String) {
        let now = Date()
        guard now.timeIntervalSince(lastEmit) >= 0.1 else { return }
        lastEmit = now
        handler(CleanProgress(phase: .scanning,
                              scannedCount: scanned,
                              foundBytes: bytes,
                              currentPath: path))
    }
}

// MARK: - Bounded min-heap

/// Keeps only the `capacity` largest entries. A full sort of every match
/// would hold tens of thousands of URLs in memory; this stays at 1000.
nonisolated private struct BoundedSizeHeap {
    struct Entry {
        let size: Int64
        let url: URL
        let access: Date?
    }

    let capacity: Int
    private(set) var totalMatches = 0
    private var elements: [Entry] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    mutating func insert(size: Int64, url: URL, access: Date?) {
        totalMatches += 1
        let entry = Entry(size: size, url: url, access: access)
        if elements.count < capacity {
            elements.append(entry)
            siftUp(elements.count - 1)
        } else if let smallest = elements.first, size > smallest.size {
            elements[0] = entry
            siftDown(0)
        }
    }

    func sortedDescending() -> [Entry] {
        elements.sorted { $0.size > $1.size }
    }

    private mutating func siftUp(_ index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard elements[child].size < elements[parent].size else { break }
            elements.swapAt(child, parent)
            child = parent
        }
    }

    private mutating func siftDown(_ index: Int) {
        var parent = index
        while true {
            let left = parent * 2 + 1
            let right = left + 1
            var smallest = parent
            if left < elements.count, elements[left].size < elements[smallest].size {
                smallest = left
            }
            if right < elements.count, elements[right].size < elements[smallest].size {
                smallest = right
            }
            guard smallest != parent else { break }
            elements.swapAt(parent, smallest)
            parent = smallest
        }
    }
}
