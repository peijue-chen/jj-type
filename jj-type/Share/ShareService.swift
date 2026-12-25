//
//  ShareService.swift
//  jj-type
//
//  MainActor coordinator for LAN sharing: owns the persisted store, the HTTP
//  server, the vault resolution and the copy-in pipeline. The server only ever
//  sees an immutable `ShareSnapshot`, so locked vaults and vanished sources
//  surface as "unavailable" on the web page without the server touching vault
//  or settings APIs.
//

import AppKit
import Darwin
import Foundation

@MainActor
final class ShareService {
    static let shared = ShareService()

    let store: ShareStore

    /// Fired (in addition to `.shareServiceChanged`) so the status menu can
    /// rebuild without a notification observer.
    var onChange: (() -> Void)?

    private(set) var accessCode: String
    private(set) var runningPort: UInt16?
    private(set) var lastError: String?
    /// Items whose copy-in is still running; settings rows show 正在复制…
    private(set) var preparingIDs: Set<UUID> = []

    private var server: LANShareServer?
    /// ProcessInfo activity held while the server runs. Without it macOS puts
    /// this LSUIElement app into App Nap as soon as the display sleeps/locks,
    /// and the HTTP listener stops answering requests (the share page hangs
    /// until the screen wakes again). `.userInitiatedAllowingIdleSystemSleep`
    /// disables App Nap WITHOUT asserting system sleep — keeping the Mac awake
    /// stays the user's explicit 防休眠 choice.
    private var activity: NSObjectProtocol?
    private weak var vaultManager: VaultManager?
    /// Watches the share location so files dropped into it from Finder show up
    /// (and copy sizes stay current) without the app polling.
    private var locationWatcher: DispatchSourceFileSystemObject?
    private var locationWatcherFD: Int32 = -1
    private var locationRefreshScheduled = false
    /// Polls configured items for deleted/moved sources so stale shares clean
    /// themselves up without a manual action.
    private var missingItemsTimer: Timer?

    var isRunning: Bool { runningPort != nil }

    private init() {
        store = ShareStore()
        accessCode = ShareAccessCode.generate()
        store.onChange = { [weak self] in
            guard let self else { return }
            self.pushSnapshot()
            self.broadcast()
        }
    }

    func configure(vaultManager: VaultManager) {
        self.vaultManager = vaultManager
        restartLocationWatcher()
        startMissingItemsWatcher()
    }

    private func startMissingItemsWatcher() {
        missingItemsTimer?.invalidate()
        pruneMissingItems()
        weak var service = self
        let timer = Timer(timeInterval: 2.0, repeats: true) { _ in
            Task { @MainActor in service?.pruneMissingItems() }
        }
        RunLoop.main.add(timer, forMode: .common)
        missingItemsTimer = timer
    }

    /// Drops configured items whose backing file is gone for good. COPY
    /// payloads gone from the share location and LINK targets deleted from
    /// disk both disappear on their own; a merely locked vault stays listed,
    /// and an ejected external volume is treated as temporarily away rather
    /// than deleted so remounting restores its shares.
    func pruneMissingItems() {
        guard vaultManager != nil else { return }
        var names: [String] = []
        var ids: [UUID] = []
        for item in store.items {
            guard !preparingIDs.contains(item.id) else { continue }
            guard resolveRoot(for: item).missing else { continue }
            guard !isTransientlyUnavailable(item) else { continue }
            ids.append(item.id)
            names.append(item.name)
        }
        guard !ids.isEmpty else { return }
        removeItems(ids)
        for name in names {
            DiagnosticLog.note("auto-removed missing share item: \(name)", file: "share.log")
        }
    }

    private func isTransientlyUnavailable(_ item: ShareItem) -> Bool {
        if let path = item.storagePath ?? item.sourcePath {
            return Self.isOnUnmountedVolume(path: path)
        }
        guard let vaultID = item.vaultID,
              let vault = vaultManager?.vaults.first(where: { $0.id == vaultID }) else {
            return false
        }
        if Self.isOnUnmountedVolume(path: vault.imagePath) { return true }
        // A stale mount map right after an eject/auto-lock makes the mounted
        // root vanish before VaultManager reconciles. Keep the share item:
        // reconcile will flip the vault to locked (preserved) instead of
        // losing the configured share.
        if let mount = vaultManager?.mountPoint(for: vault),
           !FileManager.default.fileExists(atPath: mount) {
            return true
        }
        return false
    }

    private static func isOnUnmountedVolume(path: String) -> Bool {
        let prefix = "/Volumes/"
        guard path.hasPrefix(prefix) else { return false }
        let remainder = path.dropFirst(prefix.count)
        guard let volumeName = remainder.split(separator: "/", maxSplits: 1).first,
              !volumeName.isEmpty else { return false }
        return !FileManager.default.fileExists(atPath: "/Volumes/\(volumeName)")
    }

    // MARK: - Share location

    /// The folder COPY payloads live in (and guests can browse read-only).
    var shareLocation: URL { store.shareLocation }
    var hasCustomLocation: Bool { store.customLocation != nil }

    /// nil restores the app's default location.
    func setShareLocation(_ url: URL?) throws {
        if let url {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw ShareError.storageFailed("请选择一个文件夹")
            }
            guard url.standardizedFileURL.path != "/" else {
                throw ShareError.storageFailed("不能把整个磁盘作为共享位置")
            }
            // The app's own Share root is internal bookkeeping (per-item uuid
            // folders + trash). Exposing it as the browsable share folder would
            // publish every copy payload's container and break removeItem's
            // "payload vs. uuid folder" assumption.
            let internalRoot = ShareStore.root.standardizedFileURL.path
            let chosen = url.standardizedFileURL.path
            guard chosen != internalRoot, !chosen.hasPrefix(internalRoot + "/") else {
                throw ShareError.storageFailed("不能使用应用的内部共享目录")
            }
        }
        store.setCustomLocation(url)
        restartLocationWatcher()
        refreshCopySizes()
        pushSnapshot()
        broadcast()
    }

    func setUploadsEnabled(_ enabled: Bool) {
        store.setUploadsEnabled(enabled)
    }

    /// Text-sharing note (read / write / clear from host and guest page).
    var sharedText: String { store.sharedText }
    var sharedTextUpdatedAt: Date? { store.sharedTextUpdatedAt }

    @discardableResult
    func updateSharedText(_ content: String) -> (content: String, updatedAt: Date?) {
        store.setSharedText(content)
        return (store.sharedText, store.sharedTextUpdatedAt)
    }

    func clearSharedText() {
        store.setSharedText("")
    }

    /// Called by the HTTP server after a guest upload / delete so the settings
    /// page and snapshot refresh promptly even when the filesystem watcher
    /// misses a directory event (nested uploads, APFS kqueue quirks).
    func noteExternalShareChange() {
        scheduleLocationRefresh()
    }

    /// Updates the per-item additional access code / expiry. Empty code clears
    /// the item password; nil expiry removes the time limit.
    func updateItemAccess(id: UUID, accessCode: String?, expiresAt: Date?) {
        guard var item = store.items.first(where: { $0.id == id }) else { return }
        let trimmed = accessCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        item.accessCode = trimmed.isEmpty ? nil : trimmed
        item.expiresAt = expiresAt
        store.update(item)
        pushSnapshot()
        broadcast()
    }

    private func restartLocationWatcher() {
        locationWatcher?.cancel()
        locationWatcher = nil
        locationWatcherFD = -1
        let location = store.shareLocation
        try? FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        let fd = open(location.path, O_EVTONLY)
        guard fd >= 0 else { return }
        locationWatcherFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .revoke],
            queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.scheduleLocationRefresh() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        locationWatcher = source
    }

    /// Coalesces bursts (copying a folder fires one event per entry).
    private func scheduleLocationRefresh() {
        guard !locationRefreshScheduled else { return }
        locationRefreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self else { return }
            self.locationRefreshScheduled = false
            self.pruneMissingItems()
            self.refreshCopySizes()
            self.pushSnapshot()
            self.broadcast()
        }
    }

    /// Re-measures COPY payloads that live in the watched location. Runs off
    /// the main actor; each item updates in place as its size lands.
    private func refreshCopySizes() {
        let location = store.shareLocation.standardizedFileURL.path
        let targets = store.items.filter {
            $0.mode == .copy && ($0.storagePath?.hasPrefix(location + "/") ?? false)
        }
        guard !targets.isEmpty else { return }
        Task { [weak self] in
            for item in targets {
                guard let path = item.storagePath else { continue }
                let measured = await Task.detached(priority: .utility) {
                    ShareStore.totalSize(of: URL(fileURLWithPath: path))
                }.value
                guard let self,
                      var current = self.store.items.first(where: { $0.id == item.id }) else { continue }
                guard current.sizeBytes != measured else { continue }
                current.sizeBytes = measured
                self.store.update(current)
            }
            guard let self else { return }
            self.pushSnapshot()
            self.broadcast()
        }
    }

    // MARK: - Lifecycle

    /// Called at launch: starts automatically when the user left it enabled.
    func startIfNeeded() async {
        guard store.isEnabled, server == nil else { return }
        await start()
    }

    func setEnabled(_ enabled: Bool) async {
        store.setEnabled(enabled)
        if enabled {
            await start()
        } else {
            await stop()
        }
        broadcast()
    }

    func start() async {
        guard server == nil else { return }
        accessCode = ShareAccessCode.generate()
        let candidate = LANShareServer()
        do {
            let port = try await candidate.start(preferredPort: store.port,
                                                 snapshot: currentSnapshot())
            server = candidate
            runningPort = port
            lastError = nil
            beginActivity()
            if store.port != port { store.port = port }
            DiagnosticLog.note("share server listening on \(port)", file: "share.log")
        } catch {
            lastError = "无法启动共享服务：\(error.localizedDescription)"
            DiagnosticLog.note("share server failed: \(error.localizedDescription)",
                               file: "share.log")
        }
        broadcast()
    }

    func stop() async {
        guard let server else { return }
        await server.stop()
        self.server = nil
        runningPort = nil
        endActivity()
        DiagnosticLog.note("share server stopped", file: "share.log")
        broadcast()
    }

    /// Keeps the share server out of App Nap while it is running.
    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "LAN file sharing server")
        DiagnosticLog.note("App Nap disabled while sharing", file: "share.log")
    }

    private func endActivity() {
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
        DiagnosticLog.note("App Nap assertion released", file: "share.log")
    }

    func restart() async {
        await stop()
        if store.isEnabled { await start() }
    }

    /// Re-reads the store and restarts the server so imported settings (items,
    /// enabled flag, location, port) take effect immediately.
    func reloadFromDefaults() {
        store.reloadFromDefaults()
        try? FileManager.default.createDirectory(at: store.shareLocation,
                                                 withIntermediateDirectories: true)
        restartLocationWatcher()
        Task { @MainActor [weak self] in
            await self?.restart()
        }
        pruneMissingItems()
        refreshCopySizes()
        pushSnapshot()
        broadcast()
    }

    /// Vault mount / unmount: re-resolve every vault-backed item so a locked
    /// vault immediately disappears from the web listing (and comes back on
    /// unlock).
    func vaultStateDidChange() {
        pruneMissingItems()
        pushSnapshot()
        broadcast()
    }

    // MARK: - Link / presentation

    /// Scan-me URL; nil while the service is stopped or no LAN address exists.
    var accessLink: String? {
        guard let runningPort, let ip = LANAddress.primaryIPv4() else { return nil }
        return "http://\(ip):\(runningPort)/?c=\(accessCode)"
    }

    var displayAddress: String? {
        guard let runningPort, let ip = LANAddress.primaryIPv4() else { return nil }
        return "http://\(ip):\(runningPort)"
    }

    // MARK: - Snapshot

    private func currentSnapshot() -> ShareSnapshot {
        var entries = store.items.map { item -> ShareSnapshot.Entry in
            let resolved = resolveRoot(for: item)
            return ShareSnapshot.Entry(
                id: item.id,
                name: item.name,
                mode: item.mode,
                isFolder: item.isFolder,
                rootPath: resolved.path,
                unavailableReason: resolved.reason,
                deletable: item.mode == .copy && resolved.path != nil,
                sizeBytes: item.sizeBytes,
                missing: resolved.missing,
                accessCode: item.accessCode,
                expiresAt: item.expiresAt)
        }
        // A user-chosen location is also a browsable (read-only) root, so files
        // dropped into it from Finder are visible to guests. The default
        // storage is internal bookkeeping and stays hidden.
        if let custom = store.customLocation {
            let exists = FileManager.default.fileExists(atPath: custom.path)
            let name = custom.lastPathComponent.isEmpty ? "共享文件夹" : custom.lastPathComponent
            entries.insert(ShareSnapshot.Entry(
                id: ShareStore.shareFolderID,
                name: name,
                mode: .link,
                isFolder: true,
                rootPath: exists ? custom.path : nil,
                unavailableReason: exists ? nil : "共享文件夹已不存在",
                deletable: false,
                sizeBytes: nil,
                isShareFolder: true,
                missing: !exists), at: 0)
        }
        let uploadRoot: String? = {
            guard let custom = store.customLocation else { return nil }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: custom.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return custom.standardizedFileURL.path
        }()
        return ShareSnapshot(entries: entries,
                             accessCode: accessCode,
                             trashRoot: ShareStore.trashRoot.path,
                             uploadsEnabled: store.uploadsEnabled,
                             uploadRootPath: uploadRoot,
                             sharedText: store.sharedText,
                             sharedTextUpdatedAt: store.sharedTextUpdatedAt)
    }

    private func pushSnapshot() {
        guard let server else { return }
        let snapshot = currentSnapshot()
        Task { await server.configure(snapshot) }
    }

    private func broadcast() {
        NotificationCenter.default.post(name: .shareServiceChanged, object: nil)
        onChange?()
    }

    /// Absolute root for an item, or a reason the web page can show.
    private func resolveRoot(for item: ShareItem) -> (path: String?, reason: String?, missing: Bool) {
        switch item.mode {
        case .copy:
            guard let path = item.storagePath,
                  FileManager.default.fileExists(atPath: path) else {
                return (nil, "共享副本已不存在", true)
            }
            return (path, nil, false)
        case .link:
            if let vaultID = item.vaultID {
                guard let vault = vaultManager?.vaults.first(where: { $0.id == vaultID }) else {
                    return (nil, "保险箱已从列表移除", true)
                }
                guard let mount = vaultManager?.mountPoint(for: vault) else {
                    // Locked is a temporary state, not a missing file: guests
                    // still see the card (the server answers 423).
                    return (nil, "保险箱已锁定", false)
                }
                let path = mount + "/" + (item.vaultRelativePath ?? "")
                guard FileManager.default.fileExists(atPath: path) else {
                    return (nil, "文件已不存在", true)
                }
                return (path, nil, false)
            }
            guard let path = item.sourcePath,
                  FileManager.default.fileExists(atPath: path) else {
                return (nil, "源文件已不存在", true)
            }
            return (path, nil, false)
        }
    }

    /// Absolute path for revealing in Finder, when available.
    func resolvedPath(for item: ShareItem) -> String? {
        resolveRoot(for: item).path
    }

    /// Resolved root, the reason it is unavailable, and whether the underlying
    /// file is gone for good (a locked vault is NOT missing).
    func availability(for item: ShareItem) -> (path: String?, reason: String?, missing: Bool) {
        resolveRoot(for: item)
    }

    // MARK: - Adding

    func isPreparing(_ id: UUID) -> Bool {
        preparingIDs.contains(id)
    }

    func addCopy(_ source: URL) async throws {
        let standardized = source.standardizedFileURL
        try validateSource(standardized)
        guard !isAlreadyShared(standardized.path) else { throw ShareError.alreadyShared }
        let isFolder = Self.isDirectory(standardized)

        let id = UUID()
        let usesCustomLocation = store.customLocation != nil
        let destinationDirectory: URL
        let destination: URL
        if let custom = store.customLocation {
            // In a user-chosen location the payload sits directly next to the
            // user's own files (no per-item uuid folders), with a "name 2"
            // suffix on a collision.
            destinationDirectory = custom
            destination = Self.uniqueDestination(in: custom,
                                                 name: standardized.lastPathComponent)
        } else {
            destinationDirectory = ShareStore.storageRoot
                .appendingPathComponent(id.uuidString, isDirectory: true)
            destination = destinationDirectory
                .appendingPathComponent(standardized.lastPathComponent,
                                        isDirectory: isFolder)
        }
        var item = ShareItem(id: id,
                             name: destination.lastPathComponent,
                             mode: .copy,
                             isFolder: isFolder,
                             sourcePath: standardized.path,
                             storagePath: destination.path,
                             addedAt: Date(),
                             sizeBytes: nil)

        preparingIDs.insert(id)
        store.insert(item)
        broadcast()

        do {
            try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                try fm.createDirectory(at: destinationDirectory,
                                       withIntermediateDirectories: true)
                try fm.copyItem(at: standardized, to: destination)
            }.value
        } catch {
            preparingIDs.remove(id)
            try? FileManager.default.removeItem(at: usesCustomLocation
                                                ? destination : destinationDirectory)
            store.removeItem(id: id)
            broadcast()
            throw ShareError.copyFailed(error.localizedDescription)
        }

        preparingIDs.remove(id)
        let size = await Task.detached(priority: .utility) {
            ShareStore.totalSize(of: destination)
        }.value
        item.sizeBytes = size
        store.update(item)
        broadcast()
    }

    func addLink(_ source: URL) throws {
        let standardized = source.standardizedFileURL
        try validateSource(standardized)
        guard !isAlreadyShared(standardized.path) else { throw ShareError.alreadyShared }
        let isFolder = Self.isDirectory(standardized)
        let item = ShareItem(id: UUID(),
                             name: standardized.lastPathComponent,
                             mode: .link,
                             isFolder: isFolder,
                             sourcePath: standardized.path,
                             addedAt: Date(),
                             sizeBytes: nil)
        store.insert(item)
        broadcast()
        computeSizeInBackground(for: item.id, at: standardized)
    }

    /// Vault sources are always LINK mode: copying a vault payload into the
    /// plaintext share storage would silently defeat the encryption.
    func addVaultLink(_ source: URL, vault: Vault) throws {
        guard let mount = vaultManager?.mountPoint(for: vault) else {
            throw ShareError.vaultLocked
        }
        let mountURL = URL(fileURLWithPath: mount, isDirectory: true).standardizedFileURL
        let target = source.standardizedFileURL
        guard target.path.hasPrefix(mountURL.path + "/") else {
            throw ShareError.invalidSource
        }
        let relative = String(target.path.dropFirst(mountURL.path.count + 1))
        guard !store.items.contains(where: {
            $0.vaultID == vault.id && $0.vaultRelativePath == relative
        }) else { throw ShareError.alreadyShared }

        let item = ShareItem(id: UUID(),
                             name: target.lastPathComponent,
                             mode: .link,
                             isFolder: Self.isDirectory(target),
                             vaultID: vault.id,
                             vaultRelativePath: relative,
                             addedAt: Date(),
                             sizeBytes: nil)
        store.insert(item)
        broadcast()
        computeSizeInBackground(for: item.id, at: target)
    }

    func removeItem(_ id: UUID) {
        guard let item = store.items.first(where: { $0.id == id }) else { return }
        discardPayload(of: item)
        store.removeItem(id: id)
        broadcast()
    }

    func removeItems(_ ids: [UUID]) {
        let targets = ids.compactMap { id in store.items.first(where: { $0.id == id }) }
        guard !targets.isEmpty else { return }
        for item in targets { discardPayload(of: item) }
        // One store mutation = one persisted write and one final snapshot,
        // instead of an intermediate snapshot per removed item.
        store.removeItems(ids: Set(targets.map(\.id)))
    }

    private func discardPayload(of item: ShareItem) {
        guard item.mode == .copy, let storagePath = item.storagePath else { return }
        // Default storage wraps each payload in a per-item uuid folder;
        // in a user-chosen location the payload sits among the user's
        // files, so only the payload itself may be moved.
        let payload = URL(fileURLWithPath: storagePath).standardizedFileURL
        let container = payload.deletingLastPathComponent()
        let defaultRoot = ShareStore.storageRoot.standardizedFileURL
        let victim = container.deletingLastPathComponent().path == defaultRoot.path
            ? container : payload
        if FileManager.default.fileExists(atPath: victim.path) {
            var trashed: NSURL?
            try? FileManager.default.trashItem(at: victim, resultingItemURL: &trashed)
        }
    }

    // MARK: - Helpers

    private func computeSizeInBackground(for id: UUID, at url: URL) {
        Task { [weak self] in
            let size = await Task.detached(priority: .utility) {
                ShareStore.totalSize(of: url)
            }.value
            guard let self,
                  var item = self.store.items.first(where: { $0.id == id }) else { return }
            item.sizeBytes = size
            self.store.update(item)
            self.broadcast()
        }
    }

    private func isAlreadyShared(_ path: String) -> Bool {
        store.items.contains { item in
            guard item.vaultID == nil else { return false }
            return item.hasSameSource(as: path)
        }
    }

    private func validateSource(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ShareError.missingSource
        }
        // Sharing the storage or the share location itself would recurse.
        let roots = [ShareStore.root.standardizedFileURL.path,
                     store.shareLocation.standardizedFileURL.path]
        for root in roots {
            guard url.path != root, !url.path.hasPrefix(root + "/") else {
                throw ShareError.insideStorage
            }
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    /// "name.ext" → "name.ext", "name 2.ext", "name 3.ext" …
    private static func uniqueDestination(in directory: URL, name: String) -> URL {
        ShareStore.uniqueDestination(in: directory, name: name)
    }
}

/// IPv4 address of the active LAN interface. en0 (Wi-Fi) wins; otherwise the
/// first non-loopback, non-link-local address is used.
nonisolated enum LANAddress {
    static func primaryIPv4() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        var candidates: [(name: String, address: String)] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            guard getnameinfo(address, length, &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let string = String(cString: host)
            guard !string.hasPrefix("169.254.") else { continue }
            candidates.append((String(cString: entry.pointee.ifa_name), string))
        }
        if let en0 = candidates.first(where: { $0.name == "en0" }) { return en0.address }
        return candidates.first?.address
    }

    /// All distinct LAN IPv4 addresses (the settings page lists extras when a
    /// machine has Wi-Fi + Ethernet on two networks).
    static func allIPv4() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            let string = String(cString: host)
            guard !string.hasPrefix("169.254."), !result.contains(string) else { continue }
            result.append(string)
        }
        return result
    }
}
