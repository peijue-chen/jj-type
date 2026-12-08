//
//  VaultManager.swift
//  jj-type
//
//  Owns the runtime side of the vaults: which image is mounted where, the
//  unlock/lock operations, and the automatic locking triggers (screen lock,
//  system sleep, idle, app quit). Mount state is always reconciled against
//  `hdiutil info`, so a vault mounted from Finder (double click) shows up as
//  unlocked here too.
//

import AppKit
import Darwin

@MainActor
final class VaultManager {
    /// Fired when the mounted set or an in-flight state changes.
    var onChange: (() -> Void)?

    /// vault id → actual mount point.
    private(set) var mounted: [UUID: String] = [:]
    private(set) var busyIDs: Set<UUID> = []

    private let store: SettingsStore
    private var idleTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// One vnode watch per vault, on the IMAGE's parent directory. A directory
    /// fd is delivered every add/remove/rename inside it, so a trashed or moved
    /// .sparsebundle surfaces immediately at kernel level — no polling.
    private var watchers: [UUID: DispatchSourceFileSystemObject] = [:]
    private var reconcileScheduled = false

    init(store: SettingsStore) {
        self.store = store
    }

    func start() {
        refresh()
        addObservers()
        rebuildWatchers()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let manager = self else { return }
            Task { @MainActor in manager.checkIdleLock() }
        }
    }

    /// Called by the store owner whenever the vault list changed, so the
    /// watchers track adds/removals/renames.
    func vaultsDidChange() {
        rebuildWatchers()
        reconcileFiles()
    }

    func isMounted(_ vault: Vault) -> Bool {
        mounted[vault.id] != nil
    }

    /// Read-only view of the stored vaults for features that need to list
    /// them (LAN sharing resolves vault-backed share roots by vault id).
    var vaults: [Vault] { store.vaults }

    func mountPoint(for vault: Vault) -> String? {
        mounted[vault.id]
    }

    /// Marks a multi-step file operation (edit: rename / resize / recreate) so
    /// reconcile never drops the record while its image is temporarily absent.
    func beginEdit(_ id: UUID) {
        busyIDs.insert(id)
        onChange?()
    }

    func endEdit(_ id: UUID) {
        busyIDs.remove(id)
        onChange?()
        reconcileFiles()
    }

    // MARK: - Reconcile

    /// Re-derives the mounted set from hdiutil. Vaults with an operation in
    /// flight are preserved: a `didUnmount` fired by our own detach must not
    /// clobber a just-finished unlock (and vice versa).
    func refresh() {
        Task { [weak self] in
            guard let self else { return }
            let pairs = await Task.detached(priority: .utility) {
                (try? VaultService.mountedMountPoints()) ?? [:]
            }.value
            var updated: [UUID: String] = [:]
            for vault in self.store.vaults {
                let key = vault.imageURL.standardizedFileURL.path
                if let mount = pairs[key] {
                    updated[vault.id] = mount
                }
            }
            for id in self.busyIDs {
                if let mount = self.mounted[id] {
                    updated[id] = mount
                }
            }
            if updated != self.mounted {
                self.mounted = updated
                self.onChange?()
            }
            self.reconcileFiles()
        }
    }

    // MARK: - Filesystem sync

    /// Drops records whose .sparsebundle no longer exists — but only when the
    /// PARENT directory is reachable. An unreachable parent means an ejected
    /// external volume, not a deletion, so the record stays (the UI already
    /// shows 文件缺失). Mounted vaults and in-flight edits are skipped.
    func reconcileFiles() {
        var gone: [Vault] = []
        for vault in store.vaults {
            if mounted[vault.id] != nil || busyIDs.contains(vault.id) { continue }
            if FileManager.default.fileExists(atPath: vault.imagePath) { continue }
            let parent = (vault.imagePath as NSString).deletingLastPathComponent
            if FileManager.default.fileExists(atPath: parent) {
                gone.append(vault)
            }
        }
        for vault in gone {
            DiagnosticLog.note("vault record auto-removed (image deleted): \(vault.imagePath)",
                               file: "vault.log")
            store.deleteVault(id: vault.id)
        }
    }

    /// Coalesces watcher bursts (a Trash move fires several directory events).
    private func scheduleReconcile() {        guard !reconcileScheduled else { return }
        reconcileScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self else { return }
            self.reconcileScheduled = false
            self.reconcileFiles()
        }
    }

    private func rebuildWatchers() {
        for watcher in watchers.values { watcher.cancel() }
        watchers.removeAll()
        for vault in store.vaults {
            let parent = (vault.imagePath as NSString).deletingLastPathComponent
            let fd = open(parent, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .delete, .rename, .revoke],
                queue: .global(qos: .utility)
            )
            source.setEventHandler { [weak self] in
                guard let manager = self else { return }
                Task { @MainActor in manager.scheduleReconcile() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            watchers[vault.id] = source
        }
    }

    // MARK: - Unlock / lock

    func unlock(_ vault: Vault, passphrase: String) async throws {
        if mounted[vault.id] != nil { return }
        guard !busyIDs.contains(vault.id) else { throw VaultError.busy }
        guard FileManager.default.fileExists(atPath: vault.imagePath) else {
            // The list must stop advertising a vault whose file is gone.
            reconcileFiles()
            throw VaultError.imageMissing
        }
        busyIDs.insert(vault.id)
        onChange?()
        defer {
            busyIDs.remove(vault.id)
            onChange?()
        }

        let imageURL = vault.imageURL
        let mountPoint = try await Task.detached(priority: .userInitiated) {
            try VaultService.attach(imageURL: imageURL, passphrase: passphrase)
        }.value

        mounted[vault.id] = mountPoint
        DiagnosticLog.note("unlocked \(vault.name) at \(mountPoint)", file: "vault.log")
        onChange?()
    }

    func lock(_ vault: Vault, force: Bool = false) async throws {
        guard let mountPoint = mounted[vault.id] else { return }
        guard !busyIDs.contains(vault.id) else { throw VaultError.busy }
        busyIDs.insert(vault.id)
        onChange?()
        defer {
            busyIDs.remove(vault.id)
            onChange?()
        }

        try await Task.detached(priority: .userInitiated) {
            try VaultService.detach(mountPoint: mountPoint, force: force)
        }.value

        mounted.removeValue(forKey: vault.id)
        DiagnosticLog.note("locked \(vault.name)", file: "vault.log")
        onChange?()
    }

    // MARK: - Automatic locking

    private func addObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let manager = self else { return }
                Task { @MainActor in manager.refresh() }
            })
        }
        observers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let manager = self else { return }
            Task { @MainActor in manager.lockForSystemEvent(\.lockOnSleep, reason: "系统休眠") }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let manager = self else { return }
            Task { @MainActor in manager.lockForSystemEvent(\.lockOnSleep, reason: "屏幕熄灭") }
        })
        // Undocumented but stable since 10.5; used by every screen-lock savant.
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let manager = self else { return }
            Task { @MainActor in manager.lockForSystemEvent(\.lockOnScreenLock, reason: "屏幕锁定") }
        })
    }

    private func lockForSystemEvent(_ flag: KeyPath<Vault, Bool>, reason: String) {
        let targets = store.vaults.filter { mounted[$0.id] != nil && $0[keyPath: flag] }
        for vault in targets {
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.lock(vault)
                    DiagnosticLog.note("auto-lock \(vault.name) (\(reason))", file: "vault.log")
                } catch {
                    DiagnosticLog.note("auto-lock \(vault.name) failed (\(reason)): "
                                       + error.localizedDescription, file: "vault.log")
                }
            }
        }
    }

    private func checkIdleLock() {
        guard !mounted.isEmpty else { return }
        // kCGAnyInputEventType, NOT .null: `.null` is a real (never delivered)
        // event type, so the query returns time-since-boot (measured 249853 s
        // on an uptime of ~3 days) and every vault locked on the very next
        // 30 s tick no matter what interval was configured. `.hidSystemState`
        // counts real hardware input only, so our own synthetic ⌘C/⌘V taps
        // cannot keep a vault awake.
        guard let anyInputEvent = CGEventType(rawValue: ~0) else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInputEvent)
        for vault in store.vaults {
            guard mounted[vault.id] != nil, vault.autoLockMinutes > 0 else { continue }
            guard idle >= Double(vault.autoLockMinutes * 60) else { continue }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.lock(vault)
                    DiagnosticLog.note("idle-lock \(vault.name)", file: "vault.log")
                } catch {
                    DiagnosticLog.note("idle-lock \(vault.name) failed: "
                                       + error.localizedDescription, file: "vault.log")
                }
            }
        }
    }

    /// Quit-time cleanup: detached images would otherwise stay mounted after
    /// JJType is gone (the system does that at logout, not at app quit).
    /// Blocking is acceptable here — the process is terminating anyway.
    func shutdownOnQuit() {
        let targets = store.vaults.filter { mounted[$0.id] != nil && $0.lockOnQuit }
        for vault in targets {
            guard let mountPoint = mounted[vault.id] else { continue }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = ["detach", mountPoint]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                continue
            }
            let deadline = Date().addingTimeInterval(1.5)
            while process.isRunning, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            if process.isRunning { process.terminate() }
            DiagnosticLog.note("quit-lock \(vault.name)", file: "vault.log")
        }
        mounted.removeAll()
    }
}
