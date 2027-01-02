//
//  WiredServiceManager.swift
//  jj-type
//
//  App-side owner of the "suspend / resume the broken wired link" capability.
//  It persists which wired service the watchdog disabled (so a quit / crash /
//  relaunch still knows what to re-enable before returning to the guard Wi-Fi)
//  and performs the actual flip through the privileged helper daemon when that
//  is available, falling back to spawning `networksetup` directly — which works
//  for an admin user without any escalation.
//

import Foundation
import ServiceManagement

@MainActor
final class WiredServiceManager {

    static let shared = WiredServiceManager()

    /// The wired service the watchdog suspended, persisted across relaunches.
    struct Suspended: Codable, Equatable {
        var serviceName: String
        var device: String
        var disabledAt: Double
    }

    private static let suspendedKey = "netWatch.suspendedWiredService"

    /// When the last XPC attempt failed, skip the helper and go straight to the
    /// direct fallback until this date, so a missing daemon does not cost a
    /// 3 s XPC timeout on every switch.
    private var helperBackoffUntil: Date?

    private init() {}

    // MARK: - Persistence

    var suspendedWired: Suspended? {
        get {
            guard let data = UserDefaults.standard.data(forKey: Self.suspendedKey),
                  let value = try? JSONDecoder().decode(Suspended.self, from: data) else { return nil }
            return value
        }
        set {
            if let value = newValue, let data = try? JSONEncoder().encode(value) {
                UserDefaults.standard.set(data, forKey: Self.suspendedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.suspendedKey)
            }
        }
    }

    // MARK: - Daemon registration

    /// Registers the helper daemon with launchd. Called once when the watchdog
    /// is enabled; the first call raises the one-time admin authorization prompt.
    /// The watchdog keeps working through the direct fallback until approval
    /// lands, so this never blocks startup.
    func registerDaemonIfNeeded() {
        let daemon = SMAppService.daemon(plistName: NetWatchHelperConstants.daemonPlistName)
        switch daemon.status {
        case .enabled:
            break
        case .notRegistered, .requiresApproval:
            try? daemon.register()
        case .notFound:
            NetWatchLog.note("netwatch helper daemon not found in bundle (wired suspend falls back to direct networksetup)")
        @unknown default:
            break
        }
    }

    // MARK: - Executing the flip

    /// Flips a network service on/off by its networksetup NAME. Tries the
    /// privileged daemon first (covers standard users), then falls back to a
    /// direct `networksetup` spawn (admin users). Never throws.
    func setEnabled(name: String, on: Bool) async -> (ok: Bool, error: String) {
        let helperWorthTrying = helperBackoffUntil.map { Date() >= $0 } ?? true
        if helperWorthTrying {
            if let result = await setViaHelper(name: name, on: on) {
                helperBackoffUntil = nil
                return result
            }
            // No reply within the bound — the daemon is not registered or not
            // running. Fall back, and stop paying the timeout for a while.
            helperBackoffUntil = Date().addingTimeInterval(60)
        }
        return await Task.detached {
            NetWatchProbe.setNetworkServiceEnabled(name: name, on: on)
        }.value
    }

    /// nil means "helper unavailable, fall back"; otherwise the daemon's answer.
    private func setViaHelper(name: String, on: Bool) async -> (ok: Bool, error: String)? {
        let connection = NSXPCConnection(machServiceName: NetWatchHelperConstants.machServiceName)
        connection.remoteObjectInterface = NSXPCInterface(with: NetWatchHelperProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        guard let proxy = connection.remoteObjectProxy as? NetWatchHelperProtocol else {
            return nil
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<(Bool, String)?, Never>) in
            // The XPC reply block fires on the connection's queue while the
            // timeout task runs on the main actor, so guard the single resume
            // with a lock — a CheckedContinuation resumed twice crashes.
            let lock = NSLock()
            var resumed = false
            let finish: ((Bool, String)?) -> Void = { result in
                lock.lock()
                guard !resumed else { lock.unlock(); return }
                resumed = true
                lock.unlock()
                cont.resume(returning: result)
            }
            proxy.setNetworkServiceEnabled(name: name, on: on) { ok, error in
                finish((ok, error))
            }
            // The reply never arrives when the daemon is not registered; bound
            // the wait so the caller can fall back to a direct spawn.
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                finish(nil)
            }
        }
    }
}
