//
//  NetWatchService.swift
//  jj-type
//
//  The network watchdog state machine. One timer drives everything:
//  probe → decide → act → notify. Blocking work (ping/curl/networksetup)
//  runs on a detached task; state changes stay on the main actor.
//
//  Flow on an outage:
//    network down → wait outageThreshold → join backup Wi-Fi → verify →
//    (optional) restart VPN → (optional) launch app → webhook → cooldown.
//

import AppKit

extension Notification.Name {
    static let netWatchStatusChanged = Notification.Name("jjtype.netWatch.statusChanged")
}

enum NetWatchPhase: Equatable {
    case disabled
    case healthy
    case networkDown(since: Date)
    case switching
    case recovering
    case vpnDown(since: Date)
    case failed(reason: String)
    /// Link works, but a login page blocks the internet (hotel / airport /
    /// office Wi-Fi). Nothing automatic can fix it; the user has to sign in.
    case needsLogin(host: String)

    var title: String {
        switch self {
        case .disabled: return "已停用"
        case .healthy: return "正常"
        case .networkDown: return "网络断开"
        case .switching: return "正在切换备用网络"
        case .recovering: return "正在恢复"
        case .vpnDown: return "VPN 断开"
        case .failed: return "失败"
        case .needsLogin: return "需要网页登录"
        }
    }

    /// A real outage (link / switch / VPN), as opposed to a healthy tick.
    ///
    /// Drives the recovery notice: returning to healthy from one of these states
    /// is what the user is told about ("网络已恢复"). It is NOT used for the
    /// heartbeat any more — that cadence is anchored to the last SENT heartbeat
    /// only (see `NetWatchService.maybeSendHeartbeat`).
    var isOutage: Bool {
        switch self {
        case .networkDown, .switching, .failed, .vpnDown, .recovering, .needsLogin: return true
        case .disabled, .healthy: return false
        }
    }
}

@MainActor
final class NetWatchService {
    static let shared = NetWatchService()

    private(set) var config = NetWatchConfig.default
    private(set) var phase: NetWatchPhase = .disabled
    private(set) var lastCheck: Date?
    private(set) var lastSwitch: Date?
    private(set) var lastRecovery: Date?
    private(set) var lastError: String?
    private(set) var lastProbeDetail = ""

    /// Last layer written to the log and when. A healthy 30 s tick used to
    /// append an identical "overseasOK" line every time (204 of 282 lines in a
    /// real log), which rotated away the incident that actually mattered.
    private var lastLoggedLayer: String?
    private var lastLoggedAt: Date?
    /// Throttles the "no backup network configured" skip line during a long outage.
    private var lastSkipLogAt: Date?

    /// Anchor for the heartbeat interval, PERSISTED (`UserDefaults`) so an app
    /// restart does not silently restart the count.
    ///
    /// Memory-only was a real failure mode: with a 2 h interval and an app that
    /// is relaunched (or restarted by an update) more often than that, every
    /// start re-anchored to "now" and the heartbeat never came due at all.
    ///
    /// It is re-anchored ONLY on wake from sleep (the interval counts awake
    /// time) plus an explicit user change of the interval. It is deliberately
    /// NOT re-anchored after a recovery any more: that reset pushed the next
    /// heartbeat a full interval out on every VPN blip, producing the 3-5 h gaps
    /// users saw between two heartbeats.
    private(set) var heartbeatClock: Date? {
        didSet {
            if let heartbeatClock {
                UserDefaults.standard.set(heartbeatClock.timeIntervalSince1970,
                                          forKey: Self.heartbeatClockKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.heartbeatClockKey)
            }
        }
    }

    private static let heartbeatClockKey = "netWatch.heartbeatClock"
    /// Last time a heartbeat webhook was actually delivered (shown in the UI).
    ///
    /// Persisted: the settings page reads it as 「上次心跳」, and a memory-only
    /// value made that line vanish on every relaunch — the moment it matters
    /// most ("is the watchdog still sending?").
    private(set) var lastHeartbeatSent: Date? {
        didSet {
            if let lastHeartbeatSent {
                UserDefaults.standard.set(lastHeartbeatSent.timeIntervalSince1970,
                                          forKey: Self.lastHeartbeatSentKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.lastHeartbeatSentKey)
            }
        }
    }
    private static let lastHeartbeatSentKey = "netWatch.lastHeartbeatSent"
    /// After a failed heartbeat send, wait this long before trying again so a
    /// broken endpoint is not hammered on every 30 s tick.
    private var heartbeatRetryAt: Date?
    /// Why the last heartbeat evaluation declined to send. Logged ONCE per
    /// change (not per tick) — a silent `guard` with no log line is what made
    /// "heartbeats stopped and nothing was recorded" undebuggable.
    private var heartbeatSkippedReason: String?
    /// `NSWorkspace.didWakeNotification` token, so the observer is installed
    /// once and removed on stop().
    private var wakeObserver: NSObjectProtocol?

    /// When the next attempt to return to the guard Wi-Fi is due. Persisted
    /// (`UserDefaults`) so a restart mid-wait continues the same schedule, and
    /// cleared once the guard network works (or the feature is disabled).
    private(set) var guardNextCheckAt: Date? {
        didSet {
            if let guardNextCheckAt {
                UserDefaults.standard.set(guardNextCheckAt.timeIntervalSince1970,
                                          forKey: Self.guardNextCheckKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.guardNextCheckKey)
            }
        }
    }
    private static let guardNextCheckKey = "netWatch.guardNextCheckAt"
    /// True while the guard Wi-Fi return attempt (switch / VPN quit / restore)
    /// is running. The normal probe tick is skipped during it.
    private(set) var isGuardChecking = false
    /// Identifies the currently active guard attempt. Incremented on start and
    /// invalidated by stop(): a stop + quick re-enable must not let an old
    /// in-flight attempt keep acting on the network.
    private var guardAttemptGeneration = 0
    private var activeGuardAttemptGeneration: Int?
    /// A manual "立即尝试" click arrived while a normal probe was in flight.
    /// It runs right after that probe finishes instead of being dropped.
    private var pendingManualGuardAttempt = false
    /// Guards the ONE detached look at the Wi-Fi association / tunnel process
    /// that the cold-start check needs (R17), so a slow CoreWLAN read cannot
    /// pile up behind the 30 s tick.
    private var guardColdStartScanInFlight = false
    /// Last time the cold-start check looked at the association (R17). The
    /// answer cannot change faster than minutes and the read needs the Location
    /// grant, so it is throttled instead of running on every tick.
    private var lastGuardColdStartScanAt: Date?

    /// Fired on every state change so the menu can rebuild.
    var onStatusChanged: (() -> Void)?

    /// Set once an outage has been handled. `handle()` treats a reachable
    /// network as "recovering" only when a switch actually happened — without
    /// this flag a `failed` phase (e.g. "joined but still unusable") would
    /// re-run the full VPN + app + webhook chain on every single tick.
    private var needsRecovery = false

    /// Outage anchor inherited from the PREVIOUS process (see
    /// `restoreOutageStart()`), consumed by the first verdict after launch.
    ///
    /// Exists because a quit/relaunch/update in the middle of an outage used to
    /// swallow the recovery completely: the network came back while the app was
    /// not running, so no tick ever saw the transition and the user was never
    /// told. The anchor is deliberately reported as a TIME, never as a duration
    /// — the app cannot know when the link actually came back, and "断网约 9
    /// 小时" for a 10-minute outage would be a lie.
    private var startupOutageNotice: Date?

    private weak var store: SettingsStore?
    private var timer: Timer?
    private var isChecking = false
    /// Single-flight guards: a long action must not be started twice by the
    /// next timer tick while it is still running.
    private var isSwitching = false
    private var isRestartingVPN = false
    private var isRecovering = false
    /// When the CURRENT outage began, PERSISTED (`UserDefaults`) so a `kill -9`
    /// during an outage does not restart the 断网判定 countdown.
    ///
    /// In-memory only was a real gap: the app was killed mid-outage, and on
    /// relaunch `outageStart` was nil again, so the watchdog waited the FULL
    /// `outageThresholdSeconds` (10 min by default) before switching to the
    /// backup network — even though the network had already been down for
    /// hours. A switch is exactly what the user wants most while the app is
    /// being restarted.
    ///
    /// Bounded by `outageStaleLimit`: an anchor older than that is dropped,
    /// because the Mac may have been asleep or offline in another network for
    /// days and "an outage that started 3 days ago" is fiction (and would fire
    /// a switch notification with a nonsense duration).
    private var outageStart: Date? {
        didSet { persistOutageStart() }
    }
    private static let outageStartKey = "netWatch.outageStart"
    /// A persisted outage older than 24 h is ignored on start: too old to be
    /// the same incident.
    private static let outageStaleLimit: TimeInterval = 24 * 60 * 60
    /// Short timestamp used in notification text ("11-27 01:23").
    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private var vpnDownStart: Date?
    /// True while the CURRENT `outageStart` anchor was opened by an overseas block on
    /// the guard Wi-Fi — the physical link never dropped, only the road abroad did.
    /// Only the notification wording reads it, because 「主网络中断」 there would claim
    /// a whole-network outage that never happened.
    private var overseasOnlyOutage = false
    /// One OpenVPN kill per overseas-block episode. A stale half-open tunnel IS the
    /// first suspect for this verdict, but re-killing on every 30 s tick would fight
    /// whatever connection the user starts by hand during the outage.
    private var guardTunnelKilled = false
    /// When the current captcha-free 「需要网页登录」 period began. Feeds the
    /// duration of the recovery notice — a portal visit is an outage from the
    /// user's point of view even though no action can fix it.
    private var loginStart: Date?
    /// Last tick-driven portal sign-in attempt. Rate-limits the AUTOMATIC path
    /// only: a portal may lock an account after repeated wrong credentials, and
    /// a 30 s tick would otherwise hammer it for the whole outage.
    private var lastPortalAttempt: Date?
    private var lastSwitchAttempt: Date?
    private var backoffUntil: Date?
    /// Consecutive failed VPN restarts + the exponential backoff deadline.
    private var vpnRestartFailures = 0
    private var vpnRestartBackoffUntil: Date?
    private var activity: NSObjectProtocol?

    private init() {}

    // MARK: - Lifecycle

    func configure(store: SettingsStore) {
        self.store = store
        config = store.netWatchConfig
        if config.enabled { start() }
    }

    func updateConfig(_ newConfig: NetWatchConfig) {
        let previous = config
        let sanitized = newConfig.sanitized()
        let guardChanged = previous.guardEnabled != sanitized.guardEnabled
            || previous.guardSSID != sanitized.guardSSID
            || previous.backupNetworks != sanitized.backupNetworks
        config = sanitized
        store?.netWatchConfig = sanitized

        // A return schedule only belongs to the enabled guard + backup pair.
        // Turning guard Wi-Fi off or changing either network invalidates the
        // persisted anchor; otherwise re-enabling later could pick up an
        // overdue anchor and attempt immediately instead of waiting a fresh
        // delay. Always remove the stored key too, even when memory is already
        // nil, so a stale value from an older build cannot leak in on re-enable.
        if !sanitized.hasGuardWiFi || guardChanged {
            if guardNextCheckAt != nil {
                guardNextCheckAt = nil
                NetWatchLog.note("guard poll anchor cleared (guard config changed or disabled)")
            } else {
                UserDefaults.standard.removeObject(forKey: Self.guardNextCheckKey)
            }
            if isGuardChecking {
                activeGuardAttemptGeneration = nil
                NetWatchLog.note("guard attempt invalidated (guard config changed or disabled)")
            }
        }
        // The overseas-block wording describes the network that WAS the guard when
        // the anchor opened. Once that premise is gone — the guard switched off or
        // renamed — a later recovery must not claim 「坚守 Wi-Fi」 for a network the
        // user no longer treats as one.
        if previous.guardEnabled != sanitized.guardEnabled || previous.guardSSID != sanitized.guardSSID,
           overseasOnlyOutage || guardTunnelKilled {
            overseasOnlyOutage = false
            guardTunnelKilled = false
            NetWatchLog.note("guard outage flags reset (guard toggled off or SSID changed)")
        }

        if sanitized.enabled {
            if timer == nil {
                start()
            } else if previous.checkIntervalSeconds != sanitized.checkIntervalSeconds {
                // Re-arm the timer: `start()` early-returns while a timer
                // exists, so without this a changed 检查间隔 only took effect
                // after an app restart.
                scheduleTimer()
                NetWatchLog.note("interval changed to \(sanitized.checkIntervalSeconds)s")
            }
        } else {
            stop()
        }

        // A heartbeat switch only acts when the toggle actually FLIPPED, and
        // never resets an anchor that is already counting: the settings page
        // only calls updateConfig() on a save, so a refresh of this page must
        // not throw the current window away.
        if !previous.heartbeatEnabled, sanitized.heartbeatEnabled {
            // Just switched on: a fresh interval instead of firing right away
            // on the next tick. A persisted anchor from an earlier session is
            // honoured (start() decides), so this is only the in-session case.
            if heartbeatClock == nil { heartbeatClock = Date() }
            heartbeatRetryAt = nil
            heartbeatSkippedReason = nil
            NetWatchLog.note("heartbeat enabled")
        } else if previous.heartbeatEnabled, !sanitized.heartbeatEnabled {
            heartbeatSkippedReason = nil
            NetWatchLog.note("heartbeat disabled")
        } else if previous.heartbeatEnabled, sanitized.heartbeatEnabled,
                  previous.heartbeatIntervalSeconds != sanitized.heartbeatIntervalSeconds {
            // A SHORTER interval must not wait out the old one: with 2 h
            // configured and a change to 10 min, the next heartbeat would
            // otherwise be hours away. Re-anchor only when the new interval has
            // not already elapsed, so an already-due heartbeat is not postponed
            // and the next tick sends it.
            let interval = TimeInterval(max(sanitized.heartbeatIntervalSeconds, 60))
            let elapsed = heartbeatClock.map { Date().timeIntervalSince($0) } ?? interval
            if elapsed < interval { heartbeatClock = Date() }
            heartbeatRetryAt = nil
            NetWatchLog.note("heartbeat interval changed to \(sanitized.heartbeatIntervalSeconds)s")
        }

        publishStatus()
    }

    func start() {
        guard config.enabled else { return }
        guard timer == nil else { return }
        phase = .healthy
        // Resume the persisted anchor instead of restarting the count: only a
        // FIRST run (no stored anchor) or a stale one (app was off far longer
        // than the interval — sending "still running" for a process that was
        // not running would be a lie) starts a fresh window.
        heartbeatRetryAt = nil
        heartbeatSkippedReason = nil
        let stored = UserDefaults.standard.double(forKey: Self.heartbeatClockKey)
        let interval = TimeInterval(max(config.heartbeatIntervalSeconds, 60))
        if stored > 0 {
            let anchor = Date(timeIntervalSince1970: stored)
            let age = Date().timeIntervalSince(anchor)
            if age >= 0, age < interval * 2 {
                heartbeatClock = anchor
                NetWatchLog.note("heartbeat anchor restored (age \(Int(age))s)")
            } else {
                heartbeatClock = Date()
                NetWatchLog.note("heartbeat anchor too old (\(Int(age))s), restarting")
            }
        } else {
            // First heartbeat lands one full interval after the service starts.
            heartbeatClock = Date()
        }
        // A heartbeat sent by a previous process is still the last one; the
        // settings page must not claim "never" just because the app restarted.
        let storedBeat = UserDefaults.standard.double(forKey: Self.lastHeartbeatSentKey)
        if storedBeat > 0 {
            lastHeartbeatSent = Date(timeIntervalSince1970: storedBeat)
        }
        // Resume an outage that was already in progress when this process died.
        // Without it a `kill -9` mid-outage restarted the whole 断网判定
        // countdown, delaying the backup-Wi-Fi switch the user was waiting for.
        restoreOutageStart()
        // An outage in progress must not be displayed as 正常 during the seconds
        // before the first probe answers.
        if let outageStart {
            phase = .networkDown(since: outageStart)
        }
        // A guard-Wi-Fi return wait survives a quit / update / kill: the next
        // attempt is due at the same time as before the relaunch.
        if config.hasGuardWiFi {
            let storedGuard = UserDefaults.standard.double(forKey: Self.guardNextCheckKey)
            if storedGuard > 0 {
                let next = Date(timeIntervalSince1970: storedGuard)
                guardNextCheckAt = next
                NetWatchLog.note("guard poll anchor restored (next in \(Int(next.timeIntervalSinceNow))s)")
            }
        } else if UserDefaults.standard.object(forKey: Self.guardNextCheckKey) != nil {
            guardNextCheckAt = nil
        }
        // While the Mac sleeps the timer does not fire, so a nap longer than
        // the interval would otherwise swallow a whole heartbeat window and
        // send the next one only after ANOTHER full interval. Re-anchor on
        // wake: the heartbeat then resumes on the normal cadence.
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleWake() }
            }
        }
        beginActivity()
        scheduleTimer()
        // Enabling the watchdog is the agreed trigger for the one-time admin
        // authorization of the wired-suspend helper daemon (守护启用时就弹).
        WiredServiceManager.shared.registerDaemonIfNeeded()
        // A wired link left suspended by a previous process (quit / crash before
        // the exit restore ran) must be reconciled: re-enable and verify it, or
        // re-suspend it — never leave the user's wired service silently disabled.
        if WiredServiceManager.shared.suspendedWired != nil {
            let cfg = config
            Task { [weak self] in
                _ = await self?.resumeSuspendedWiredIfAny(config: cfg)
            }
        }
        NetWatchLog.note("service started interval=\(config.checkIntervalSeconds)s")
        checkNow()
        publishStatus()
    }

    /// Stops the watchdog.
    ///
    /// `preservingOutage` distinguishes the two very different reasons for
    /// stopping:
    ///   - the USER disabled the watchdog → the outage (if any) is not ours to
    ///     remember; re-enabling must start from a clean slate, otherwise a
    ///     stale `needsRecovery` / `outageStart` would switch Wi-Fi the moment
    ///     the toggle comes back on.
    ///   - the PROCESS is going away (quit / app update / relaunch) → an outage
    ///     that is in progress must SURVIVE, exactly like the `kill -9` case,
    ///     or a relaunch mid-outage waits out a whole fresh threshold.
    func stop(preservingOutage: Bool = false) {
        // Idempotent: the settings page saves on every keystroke and calls
        // updateConfig() each time, so a disabled watchdog used to append
        // "service stopped" dozens of times in a row.
        guard timer != nil || phase != .disabled else { return }
        timer?.invalidate()
        timer = nil
        // Invalidate any in-flight guard attempt: its remaining awaits must
        // not switch networks / restore OpenVPN after the watchdog was turned
        // off (even if it is re-enabled before the blocking work returns).
        activeGuardAttemptGeneration = nil
        pendingManualGuardAttempt = false
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        endActivity()
        // The watchdog is going away (disabled or the process exiting): hand the
        // user's wired service back if it was suspended for a failover. Best
        // effort — the direct spawn finishes fast for admin users; a standard
        // user relies on the helper, and a failed restore is reconciled on the
        // next start().
        restoreSuspendedWiredIfAny()
        // Drop every transient state: re-enabling later must start from a clean
        // slate, otherwise a stale `needsRecovery` / `outageStart` would fire a
        // VPN restart and an app launch the user never triggered.
        needsRecovery = false
        if !preservingOutage {
            // Clearing this also erases the PERSISTED anchor (see didSet).
            outageStart = nil
            // Guard-Wi-Fi polling belongs to the current outage session: a
            // user who turns the watchdog off must not have it switch networks
            // after re-enabling. A process exit keeps the anchor (like the
            // heartbeat / outage anchors) so a relaunch can resume the wait.
            guardNextCheckAt = nil
        }
        vpnDownStart = nil
        loginStart = nil
        startupOutageNotice = nil
        lastSwitchAttempt = nil
        backoffUntil = nil
        isChecking = false
        lastError = nil
        // A quit/relaunch keeps the heartbeat anchor for the same reason as the
        // outage anchor: an app restarted more often than the interval would
        // otherwise never reach a heartbeat. The anchor is still bounded on
        // start() (see restore), so a long absence cannot replay an old window.
        if !preservingOutage {
            heartbeatClock = nil
        }
        heartbeatRetryAt = nil
        heartbeatSkippedReason = nil
        lastLoggedLayer = nil
        lastLoggedAt = nil
        lastSkipLogAt = nil
        phase = .disabled
        NetWatchLog.note("service stopped")
        publishStatus()
    }

    // MARK: - Outage persistence

    private func persistOutageStart() {
        if let outageStart {
            UserDefaults.standard.set(outageStart.timeIntervalSince1970,
                                      forKey: Self.outageStartKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.outageStartKey)
        }
    }

    /// Reloads the outage anchor written by a previous process.
    ///
    /// The value is READ BEFORE any assignment: `outageStart`'s `didSet`
    /// rewrites the stored key, so clearing the property first would delete the
    /// very value being restored (an easy self-inflicted bug).
    private func restoreOutageStart() {
        let stored = UserDefaults.standard.double(forKey: Self.outageStartKey)
        guard stored > 0 else { return }
        let anchor = Date(timeIntervalSince1970: stored)
        let age = Date().timeIntervalSince(anchor)
        if age < 0 || age > Self.outageStaleLimit {
            // Drop the stale default so the next real outage starts clean.
            outageStart = nil
            NetWatchLog.note("outage anchor discarded (age \(Int(age))s)")
            return
        }
        // Restored as a SUSPICION only: the probe this start() triggers decides
        // whether the network is really still down, and `handle()` clears the
        // anchor on the first `.overseasOK` tick. Marking it here means a still
        // broken network switches to the backup Wi-Fi immediately instead of
        // waiting out a fresh threshold.
        outageStart = anchor
        // The first probe this start() triggers decides what the anchor means:
        // still down → the normal outage flow (switch / VPN, and its own notice
        // when it ends), already up → the recovery happened while the app was
        // not running, so it has to be reported here.
        startupOutageNotice = anchor
        NetWatchLog.note("outage anchor restored (in progress for \(Int(age))s)")
    }

    // MARK: - Manual actions

    func checkNow() {
        guard config.enabled, !isChecking else { return }
        // A VPN restart can take minutes (two full kill+launch cycles). Probing
        // during it would read "vpn down" and re-enter the restart path, so the
        // tick is skipped until the current action finishes.
        guard !isRestartingVPN, !isSwitching, !isRecovering, !isGuardChecking else { return }
        isChecking = true
        let cfg = config
        Task { [weak self] in
            // One call answers all three layers (link → overseas → domestic).
            // The VPN service state is no longer part of the verdict: an
            // overseas URL that actually opens is the proof, and it also covers
            // VPNs that are not provided by a system VPN service.
            let connectivity = await Task.detached {
                NetWatchProbe.probeConnectivity(overseasURL: cfg.overseasProbeURL,
                                               domesticURL: cfg.domesticProbeURL)
            }.value
            // `handle` clears the flag on the normal path. When the service is
            // already gone there is nothing left to freeze, so a plain `if let`
            // is enough — the old `self?.handle` left `isChecking` stuck true
            // whenever a probe outlived a re-created service.
            if let self {
                self.handle(connectivity: connectivity, config: cfg)
                self.maybeStartGuardAttempt()
                if self.pendingManualGuardAttempt {
                    self.pendingManualGuardAttempt = false
                    // A recovery task may have just been queued by handle(); only a
                    // settled tick can start a manual attempt — same gate the poll uses,
                    // so 「立即尝试」 works on a backup whose VPN never came up too.
                    if self.guardPollPhaseAllows, !self.needsRecovery {
                        self.startGuardAttempt(config: self.config, manual: true)
                    } else {
                        NetWatchLog.note("manual guard attempt skipped: tick still settling (phase=\(self.phase))")
                    }
                }
            }
        }
    }

    /// Joins the backup Wi-Fi immediately, bypassing the outage threshold.
    ///
    /// A manual switch is a user-initiated action, NOT an outage: it must never
    /// leave `needsRecovery` set, or the next successful probe would fire the
    /// whole VPN + app + webhook chain the user never asked for.
    func switchNow() {
        guard config.enabled, !isGuardChecking else { return }
        let cfg = config
        Task { [weak self] in
            await self?.runSwitch(config: cfg, manual: true)
        }
    }

    /// Settings-page 「测试连接」: joins ONE backup network for real, signs in to its
    /// web portal when the probe hits one, brings OpenVPN up on it, and reports whether
    /// the road abroad actually opens — the same three layers an automatic failover has
    /// to pass, narrowed to this network.
    ///
    /// Deliberately independent of `config.enabled` (testing is how the user decides
    /// whether to switch the watchdog on), and it does NOT run the app / webhook chain:
    /// a test answers a question, it is not a failover announcement. The machine stays
    /// on the tested network afterwards.
    func testBackupNetwork(ssid: String) async -> (Bool, String) {
        guard !isSwitching, !isGuardChecking else {
            return (false, "守护正在切换网络，请等它结束后再测试")
        }
        // Read the SAVED entry, not the form: joining and portal sign-in both key off
        // the SSID in the config / Keychain, so an unsaved row would test the wrong
        // (or a stale) network.
        guard let network = config.backupNetwork(for: ssid) else {
            return (false, "请先填写并保存该网络的 Wi-Fi 名称")
        }
        isSwitching = true
        defer { isSwitching = false }
        let interface = config.wifiInterface.isEmpty
            ? NetWatchProbe.detectWiFiInterface()
            : config.wifiInterface
        NetWatchLog.note("test connect ssid=\(ssid) interface=\(interface)")
        let attempt = await attemptBackupNetwork(network, interface: interface, keepPoweredOn: true)
        let portal = attempt.portalNote.map { "，\($0)" } ?? ""
        guard attempt.usable else {
            NetWatchLog.note("test connect failed ssid=\(ssid): \(attempt.failureReason) (\(attempt.connectivity.detail))")
            return (false, "\(attempt.failureReason)\(portal)（网卡 \(interface)）")
        }
        // Layer three, with the same rule as an automatic switch: a network that only
        // carries domestic traffic is NOT "能正常上网" unless OpenVPN can establish the
        // road abroad through it. `bringVPNUp` skips the restart when the network
        // already reaches overseas by itself, and when VPN handling is off the link
        // alone is the contract — so a green verdict here means the backup list would
        // really stop on this network.
        //
        // Both the unbound overseas probe and the tunnel verification answer for
        // whichever interface owns the DEFAULT ROUTE. With a cable plugged in at the
        // same time, that is the wired link, so a green light would be wired's merit —
        // say so instead of crediting the Wi-Fi being tested.
        let primary = await Task.detached { NetWatchProbe.primaryNetworkInterface() }.value
        let caveat = (primary != nil && primary != interface)
            ? "；注意：默认路由此刻在 \(primary ?? "其他网卡") 上，国外这一层不能算作「\(ssid)」的成绩（拔掉网线再测才准确）"
            : ""
        let cfg = config
        let vpn = await bringVPNUp(config: cfg, connectivity: attempt.connectivity)
        let suffix = "（网卡 \(interface)）"
        guard vpn.ok else {
            NetWatchLog.note("test connect failed ssid=\(ssid): \(vpn.detail) (\(attempt.connectivity.detail))")
            return (false, "已连上「\(ssid)」\(portal)，国内可上网，但 \(vpn.detail)——按备用网络的三层判定它不算可用，机器仍停留在该网络\(suffix)\(caveat)")
        }
        let verdict: String
        if attempt.connectivity.overseasReachable {
            verdict = "国内 / 国外均可直接访问，未使用 OpenVPN"
        } else if !cfg.vpnTestEnabled || cfg.vpnAppPath.isEmpty {
            verdict = "国内可上网（已关闭 VPN 自动处理，未验证国外）"
        } else {
            verdict = "国内可上网，并已在该网络上打开 OpenVPN 打通国外"
        }
        NetWatchLog.note("test connect ok ssid=\(ssid) layer=\(layerName(attempt.connectivity)) vpn=\(vpn.detail) primary=\(primary ?? "nil")")
        return (true, "已连上「\(ssid)」：\(verdict)\(portal)\(suffix)\(caveat)")
    }

    func sendTestWebhook() async -> Bool {
        guard config.webhookEnabled, !config.webhookURL.isEmpty else { return false }
        // A watchdog that never probed (just launched / disabled) still has the
        // placeholder label — resolve it so the test message shows the real
        // network instead of 「未知」.
        if !NetWatchNetworkLabel.isResolved {
            let label = await Task.detached { NetWatchProbe.currentNetworkLabel() }.value
            NetWatchNetworkLabel.commit(label)
        }
        let message = NetWatchMessage(
            kind: .test,
            reason: "用户在设置页手动点击了「发送测试通知」",
            result: "Webhook 链路连通，通知可正常送达",
            detail: "检查间隔 \(config.checkIntervalSeconds)s · 断网判定 \(config.outageThresholdSeconds)s")
        return await NetWatchWebhook.send(urlString: config.webhookURL, text: message.text)
    }

    /// 「立即测试 VPN」 — user-initiated, so it bypasses the grace period and
    /// always uses the graceful path (never SIGKILL) to keep the GUI session.
    func testVPNNow() async -> Bool {
        // Never compete with the watchdog for the VPN app: a second concurrent
        // kill+launch would leave two instances and an unpredictable tunnel.
        guard !isRestartingVPN, !isGuardChecking else { return false }
        isRestartingVPN = true
        defer { isRestartingVPN = false }

        let cfg = config
        // "Is the VPN working?" is answered by the overseas link, so a VPN that
        // is not a system VPN service is judged correctly too.
        let current = await Task.detached { NetWatchProbe.httpProbe(url: cfg.overseasProbeURL) }.value
        if current.reachable {
            // The tunnel is fine: drop any stale degraded anchor, otherwise the
            // NEXT unrelated `.overseasOK` tick would report a bogus "down for
            // hours" duration in its recovery notice.
            vpnDownStart = nil
            vpnRestartFailures = 0
            vpnRestartBackoffUntil = nil
            return true
        }
        // `restartVPN` polls the overseas link itself; its result is the verdict.
        let ok = await Task.detached {
            NetWatchProbe.restartVPN(appPath: cfg.vpnAppPath,
                                     domesticURL: cfg.domesticProbeURL,
                                     verifyURL: cfg.overseasProbeURL,
                                     waitSeconds: cfg.vpnWaitSeconds)
        }.value
        if ok {
            vpnDownStart = nil
            vpnRestartFailures = 0
            vpnRestartBackoffUntil = nil
        }
        return ok
    }

    // MARK: - State machine

    /// Three-layer decision, in the order the user asked for.
    ///
    ///   noLink      → 基本网络都不通：直接走「备用网络 → OpenVPN → App」
    ///   localOnly   → 国内通、国外不通：在备用网络上只重启 OpenVPN，不动网络；在
    ///                 坚守 Wi-Fi 上则当成这个网络真断了（坚守本来就不跑 OpenVPN），
    ///                 走同一条「备用网络 → OpenVPN → App」链路
    ///   overseasOK  → 国外真的能访问：健康（顺带跑一次待办恢复链）
    ///
    /// The VPN service state is intentionally NOT consulted here — the overseas
    /// URL is the ground truth, which also covers VPNs that are not a system
    /// VPN service.
    private func handle(connectivity: Connectivity, config: NetWatchConfig) {
        isChecking = false
        // A probe can outlive a stop() (the watchdog was disabled while the
        // request was in flight). Acting on it would flip the phase back to
        // .healthy and show "正常" while the timer is already gone.
        guard self.config.enabled else { return }
        // Consumed exactly once: this first verdict decides whether the outage
        // inherited from the previous process is still running (normal flow) or
        // already over (startup notice).
        let inheritedOutage = startupOutageNotice
        startupOutageNotice = nil
        lastCheck = Date()
        lastProbeDetail = connectivity.detail
        // A layer change always logs; a repeated layer logs once per 30 min
        // when healthy and once per 5 min when degraded, so a long outage stays
        // readable without flooding the file.
        let shouldLog = shouldLogCheck(connectivity)
        if shouldLog {
            NetWatchLog.note("check layer=\(layerName(connectivity)) detail=\(connectivity.detail)")
        }

        switch connectivity {
        case .overseasOK:
            // Captured before the phase is mutated: a transition from anything
            // other than `.healthy` means the network just came back, and a
            // recovery notice is due.
            let wasHealthy = phase == .healthy
            // A real link/VPN outage (as opposed to a healthy tick).
            let wasDown = phase.isOutage
            // READ THE DURATIONS BEFORE CLEARING THE ANCHORS. This used to be
            // the other way round, so `outageDuration` always saw a nil start
            // and the recovery notification reported "未能确定中断时长" for
            // every real outage.
            let outage = outageDuration
            // A link outage that cleared while the tunnel was still blocked
            // leaves only `vpnDownStart` behind — the longest of the three is
            // the honest "how long was it unusable" figure.
            let vpnDown = vpnDownStart.map { Int(Date().timeIntervalSince($0)) } ?? 0
            let portalDown = loginStart.map { Int(Date().timeIntervalSince($0)) } ?? 0
            let downSeconds = max(outage, max(vpnDown, portalDown))
            let justRecovered = !wasHealthy && wasDown
            // READ BEFORE the anchors are cleared: the recovery text has to say
            // whether this was a whole-network outage or only the road abroad.
            let wasOverseasOnlyOutage = overseasOnlyOutage
            // READ BEFORE the healthy reset below zeroes it, otherwise the
            // 「此前 VPN 重启未成功」 branch could never be reached and every
            // recovery claimed 「VPN 未重启」 even after 19 failed restarts.
            let failedRestarts = vpnRestartFailures
            outageStart = nil
            loginStart = nil
            overseasOnlyOutage = false
            guardTunnelKilled = false
            // The network answers abroad again — a return deadline the failover
            // chain armed hours ago must not keep the machine on the rescue link
            // (see `refreshGuardDeadlineAfterRecovery`).
            if justRecovered { refreshGuardDeadlineAfterRecovery(config: config) }
            if needsRecovery {
                needsRecovery = false
                Task { [weak self] in
                    await self?.runRecovery(config: config, connectivity: connectivity,
                                            outageSeconds: outage)
                }
            } else {
                phase = .healthy
                vpnDownStart = nil
                // A stale 「最近错误」 must not survive a clean probe (it used to
                // stay on screen forever after e.g. one failed switch).
                lastError = nil
                // Healthy again: forget the failure history so a future incident
                // starts from a 2-minute backoff, not a 30-minute one.
                vpnRestartFailures = 0
                vpnRestartBackoffUntil = nil
                // The recovery chain never ran (the link came back before the
                // 断网判定 threshold, or the tunnel reconnected on its own), so
                // this is the ONLY place that can tell the user "it is back".
                // It fires on the very tick that detected the recovery, which
                // is what 「恢复后马上有通知」 means — these incidents used to
                // be completely silent.
                //
                // The 恢复通知最小中断 floor exists ONLY for tunnel / portal
                // blips (a short `localOnly` or captive-portal visit). A real
                // link outage (`outage > 0` means `.noLink` was seen since the
                // anchors were cleared, i.e. `outageStart` was set on a
                // no-link tick) ALWAYS reports its recovery — a measured 32 s
                // no-link outage (2026-12-15 10:29) fell under the 60 s floor
                // and went silent, which is exactly what the user reported.
                if let inheritedOutage {
                    // The outage ended while the previous process was gone: no
                    // tick saw the transition, so this first healthy probe is
                    // the only chance to say "it is back". Checked BEFORE the
                    // normal notice because the inherited anchor would make the
                    // duration include the time the app spent closed.
                    sendStartupRecoveryNotice(config: config,
                                              anchor: inheritedOutage,
                                              detail: connectivity.detail)
                } else if justRecovered,
                          outage > 0 || downSeconds >= config.recoveryNoticeMinSeconds {
                    let recoveryResult: String
                    if wasOverseasOnlyOutage {
                        recoveryResult = "坚守 Wi-Fi 的国外访问已恢复，未切到备用网络"
                    } else if outage > 0 {
                        recoveryResult = "网络已自行恢复，未触发备用网络切换"
                    } else if portalDown > 0 {
                        recoveryResult = "网页登录已完成，网络恢复"
                    } else if failedRestarts > 0 {
                        recoveryResult = "国外链接已恢复（此前 VPN 重启未成功）"
                    } else {
                        recoveryResult = "国外链接已恢复，VPN 未重启"
                    }
                    sendRecoveryNotice(config: config,
                                       seconds: downSeconds,
                                       result: recoveryResult,
                                       detail: connectivity.detail)
                }
            }
            // The heartbeat clock is deliberately NOT re-anchored on recovery
            // any more. The anchor means "the last heartbeat was actually sent",
            // and resetting it here pushed the next one a FULL interval out: a
            // real log showed 09:09 → 12:01 and 15:05 → 20:23 (3-5 h) because
            // every brief `localOnly` blip reset it again. Only wake-from-sleep
            // re-anchors (the interval counts AWAKE time) — see handleWake().
            if config.webhookEnabled {
                Task { await NetWatchWebhook.flush(urlString: config.webhookURL) }
            }
            maybeSendHeartbeat(config: config)

        case .localOnly(let domestic, let overseas):
            // The guard Wi-Fi is the ONE network that is not supposed to need
            // OpenVPN — returning to it QUITS the client and then requires the
            // network itself to answer overseas. So this verdict there is not a
            // tunnel problem, it is that network being genuinely unusable, and the
            // answer is the backup ladder instead of a VPN restart.
            if isOnGuardWiFi(config: config) {
                handleGuardOverseasBlock(config: config,
                                         domestic: domestic,
                                         overseas: overseas,
                                         shouldLog: shouldLog)
                break
            }
            // The whole network is fine, only the road abroad is broken.
            // Switching Wi-Fi would be pointless — restart OpenVPN instead.
            if shouldLog {
                NetWatchLog.note("overseas unreachable (\(overseas)) but domestic ok → \(config.vpnTestEnabled ? "restart vpn" : "vpn checks disabled")")
            }
            // Leaving a portal: 403/5xx abroad while the domestic link answers.
            // The portal verdict is never part of a recovery chain, so this is
            // not announced as "网络已恢复" — the block simply cleared.
            if case .needsLogin(let host) = phase {
                NetWatchLog.note("left captive portal at \(host): overseas now answers (\(overseas))")
                lastError = nil
            }
            loginStart = nil
            // Keep the link-outage anchor while a recovery chain is still
            // pending: the real "how long was it down" figure is reported by
            // runRecovery(), and clearing it here made every switched outage
            // report "未能确定中断时长".
            if !needsRecovery {
                outageStart = nil
            }
            guard config.vpnTestEnabled else {
                // The user turned VPN handling off, so nothing is restarted.
                // Do NOT report `.healthy` though: the overseas link is still
                // down, and a green "正常" would hide that.
                //
                // The degraded start is KEPT (not nil'ed) so the eventual
                // recovery notice can report a real duration instead of
                // "未能确定中断时长".
                if vpnDownStart == nil { vpnDownStart = Date() }
                phase = .failed(reason: "国外不可访问（已关闭 VPN 自动处理）")
                lastError = "国外不可访问：国内正常（\(domestic)），国外失败（\(overseas)）"
                break
            }
            handleVPNDown(config: config, overseasBlocked: true, shouldLog: shouldLog)
            if config.webhookEnabled {
                Task { await NetWatchWebhook.flush(urlString: config.webhookURL) }
            }

        case .captivePortal(let host):
            // The link is up but every request lands on a login page. No
            // automatic action exists (the watchdog cannot type credentials),
            // and switching the backup network / restarting the VPN would be
            // pure guesswork. Report it once and keep probing: the moment the
            // user finishes the login in a browser, the next tick returns to
            // `.overseasOK` and the normal recovery notice fires.
            //
            // Cleared like a link outage, so the heartbeat stays quiet while the
            // portal is up (a "still running" message would be misleading when
            // nothing actually works).
            if shouldLog {
                NetWatchLog.note("captive portal detected at \(host) — 需要网页登录")
            }
            // Remembered so the recovery notice can say how long the network was
            // unusable (a portal visit is a real outage from the user's point of
            // view, it just cannot be fixed automatically).
            if loginStart == nil { loginStart = Date() }
            if !needsRecovery { outageStart = nil }
            vpnDownStart = nil
            phase = .needsLogin(host: host)
            lastError = "网络需要网页登录（\(host)）"
            // … except when it IS fixable: the session can expire while the Wi-Fi
            // association stays up (a DHCP renew, an AP reboot), and re-signing in
            // beats telling the user to open a browser.
            attemptPortalLoginFromTick()

        case .noLink(let reason):
            // Not even the domestic internet works. Do not call any API yet —
            // this is the "switch to the backup line, then bring the VPN up"
            // road, which is exactly what runSwitch() does.
            if shouldLog {
                NetWatchLog.note("no link (\(reason)) → backup network path")
            }
            // A dead link supersedes an overseas-only anchor opened on the guard
            // Wi-Fi: from this tick on 「主网络中断」 is literally true.
            overseasOnlyOutage = false
            if outageStart == nil {
                outageStart = Date()
                NetWatchLog.note("outage started, threshold \(config.outageThresholdSeconds)s")
            }
            phase = .networkDown(since: outageStart ?? Date())
            if shouldSwitch(config: config) {
                // Mark now, not after the switch: the switch may legitimately
                // fail, and the next reachable tick must still run the recovery
                // chain once instead of silently declaring "healthy".
                needsRecovery = true
                Task { [weak self] in await self?.runSwitch(config: config) }
            }
        }
        publishStatus()
    }

    private func layerName(_ connectivity: Connectivity) -> String {
        switch connectivity {
        case .noLink: return "noLink"
        case .localOnly: return "localOnly"
        case .overseasOK: return "overseasOK"
        case .captivePortal: return "needsLogin"
        }
    }

    /// Rate-limits the per-tick "check" lines: true on a layer change, or when
    /// the current layer has not been logged for its interval (30 min healthy,
    /// 5 min degraded). Keeps the log proportional to events, not to ticks.
    private func shouldLogCheck(_ connectivity: Connectivity) -> Bool {
        let layer = layerName(connectivity)
        let healthy: Bool
        if case .overseasOK = connectivity { healthy = true } else { healthy = false }
        let interval: TimeInterval = healthy ? 30 * 60 : 5 * 60
        let now = Date()
        if layer == lastLoggedLayer, let last = lastLoggedAt,
           now.timeIntervalSince(last) < interval {
            return false
        }
        lastLoggedLayer = layer
        lastLoggedAt = now
        return true
    }

    /// Seconds since the outage started (0 when the network never went down).
    private var outageDuration: Int {
        guard let outageStart else { return 0 }
        return Int(Date().timeIntervalSince(outageStart))
    }

    /// 「主网络中断 约 X」 phrased for what the outage anchor ACTUALLY measured.
    ///
    /// One anchor now serves three different incidents, and a flat 「主网络中断」 claims
    /// a whole-network drop the probes never saw in two of them: the VPN escalation
    /// ladder (the link never dropped, so `seconds` is 0) and an overseas block on the
    /// guard Wi-Fi (`overseasOnlyOutage`, where domestic kept answering the whole time).
    private func outagePhrase(_ seconds: Int) -> String {
        if seconds <= 0 { return "出国的路长时间打不通" }
        if overseasOnlyOutage { return "坚守 Wi-Fi 国外访问中断 \(outageText(seconds))" }
        return "主网络中断 \(outageText(seconds))"
    }

    /// Human-readable "how long the network was down" for the notification.
    private func outageText(_ seconds: Int) -> String {
        if seconds <= 0 { return "未能确定中断时长" }
        if seconds < 60 { return "约 \(seconds) 秒" }
        let minutes = seconds / 60
        if minutes < 60 { return "约 \(minutes) 分钟" }
        return "约 \(minutes / 60) 小时 \(minutes % 60) 分钟"
    }

    // MARK: - Heartbeat

    /// Sends the periodic "still running" webhook.
    ///
    /// Called from the healthy branch of `handle()`, i.e. on the normal probe
    /// tick — there is no dedicated timer. The heartbeat only fires once the
    /// configured interval has elapsed, so with a 30 s check interval it lands
    /// within 30 s of the target. The anchor is the last SENT heartbeat, so the
    /// cadence stays honest even across outages and recoveries.
    ///
    /// Deliberately uses `NetWatchWebhook.send` (not `deliver`): a heartbeat is
    /// only meaningful "now", so a failed one must NOT enter the offline queue
    /// and get replayed hours later next to a real alert.
    private func maybeSendHeartbeat(config: NetWatchConfig) {
        let now = Date()

        // Every rejection reason is logged once per change. A bare `return`
        // used to make a stalled heartbeat invisible in netwatch.log.
        func skip(_ reason: String) {
            guard heartbeatSkippedReason != reason else { return }
            heartbeatSkippedReason = reason
            NetWatchLog.note("heartbeat skipped: \(reason)")
        }

        guard config.heartbeatEnabled else { return skip("disabled") }
        guard config.webhookEnabled, !config.webhookURL.isEmpty else {
            return skip("webhook disabled or URL empty")
        }
        guard !needsRecovery, phase == .healthy else {
            return skip("not healthy (phase=\(phase.title) needsRecovery=\(needsRecovery))")
        }
        if let heartbeatRetryAt, now < heartbeatRetryAt {
            return skip("retry backoff until \(Int(heartbeatRetryAt.timeIntervalSince(now)))s")
        }

        guard let clock = heartbeatClock else {
            heartbeatClock = now
            return skip("no anchor yet, starting a fresh interval")
        }

        let interval = TimeInterval(max(config.heartbeatIntervalSeconds, 60))
        let elapsed = now.timeIntervalSince(clock)
        guard elapsed >= interval else { return }

        heartbeatSkippedReason = nil

        // Claim the slot before the async send so a slow webhook cannot make
        // the next tick send a second heartbeat.
        heartbeatClock = now
        heartbeatRetryAt = nil

        let message = NetWatchMessage(
            kind: .heartbeat,
            reason: "距上次心跳 \(durationText(elapsed))",
            result: "网络正常，守护进程仍在运行",
            detail: "检查间隔 \(config.checkIntervalSeconds)s · 心跳间隔 \(config.heartbeatIntervalSeconds)s")
        NetWatchLog.note("heartbeat sending (interval elapsed \(Int(elapsed))s)")

        Task { [weak self] in
            let ok = await NetWatchWebhook.send(urlString: config.webhookURL, text: message.text)
            guard let self else { return }
            if ok {
                self.lastHeartbeatSent = Date()
                self.heartbeatSkippedReason = nil
                NetWatchLog.note("heartbeat sent")
                // Refresh the settings page / menu so 「上次心跳」 updates.
                self.publishStatus()
            } else {
                // Roll the clock back so the next attempt still counts as "due",
                // and gate it for 5 minutes so a broken endpoint is not hit on
                // every tick.
                //
                // Only if nothing else has moved the clock in the meantime: a
                // wake, a stop/start or an interval change re-anchors it to
                // "now", and that must win — otherwise a slow failing send
                // would resurrect a stale anchor and fire an early heartbeat.
                if self.heartbeatClock == now {
                    self.heartbeatClock = clock
                    self.heartbeatRetryAt = Date().addingTimeInterval(300)
                    NetWatchLog.note("heartbeat failed, retry in 300s")
                } else {
                    NetWatchLog.note("heartbeat failed (clock already reset, next attempt after a full interval)")
                }
            }
        }
    }

    /// "约 2 小时 3 分钟" style duration for the heartbeat message.
    private func durationText(_ seconds: TimeInterval) -> String {
        let total = max(Int(seconds), 0)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 { return "约 \(hours) 小时 \(minutes) 分钟" }
        if minutes > 0 { return "约 \(minutes) 分钟" }
        return "约 \(total) 秒"
    }

    private func shouldSwitch(config: NetWatchConfig) -> Bool {
        guard let outageStart else { return false }
        guard Date().timeIntervalSince(outageStart) >= Double(config.outageThresholdSeconds) else { return false }
        if let backoffUntil, Date() < backoffUntil { return false }
        if let lastSwitchAttempt,
           Date().timeIntervalSince(lastSwitchAttempt) < Double(config.switchCooldownSeconds) {
            return false
        }
        return true
    }

    /// Whether the network the LAST probe ran on is the guard Wi-Fi.
    ///
    /// Answered from the label `probeConnectivity` commits BEFORE its HTTP layers run
    /// (`NetWatchNetworkLabel`), which keeps this synchronous inside a tick — asking
    /// `networksetup` again here would spawn a subprocess on the main actor. The label
    /// names the PRIMARY interface, so a wired link that merely has the guard SSID
    /// associated does NOT count: traffic is not going through the guard network then.
    private func isOnGuardWiFi(config: NetWatchConfig) -> Bool {
        // `hasGuardWiFi` carries the whole precondition: the 坚守 toggle is on, a
        // guard SSID is filled in, AND at least one backup network exists to fall
        // back to. Without a backup there is nothing to switch to, so the VPN
        // ladder stays the only remedy and the old behavior is correct.
        guard config.hasGuardWiFi else { return false }
        return NetWatchNetworkLabel.cached == "Wi-Fi「\(config.guardSSID)」"
    }

    /// 「坚守 Wi-Fi 上国内通、国外不通」 handled as a real outage of that network.
    ///
    /// OpenVPN is deliberately NOT restarted here: the guard network is the one place
    /// the user does not run it, so the VPN ladder would only nag about a tunnel that
    /// is supposed to be absent — and it can never fix a network that blocks the road
    /// abroad itself. Instead:
    ///
    ///   1. the SAME 断网判定 threshold as a dead link starts counting;
    ///   2. a leftover half-open tunnel is killed ONCE, because that is the one thing
    ///      able to fake this verdict on a perfectly good guard network;
    ///   3. once the threshold passes the machine walks the backup list
    ///      (kill OpenVPN → 备用 1 → 网页认证 → 打开 OpenVPN → 三层验证), which is the
    ///      rule: 坚守上国外不通就当它真断了。
    private func handleGuardOverseasBlock(config: NetWatchConfig,
                                          domestic: String,
                                          overseas: String,
                                          shouldLog: Bool) {
        if outageStart == nil {
            outageStart = Date()
            overseasOnlyOutage = true
            guardTunnelKilled = false
            NetWatchLog.note("guard wifi overseas blocked (domestic \(domestic), overseas \(overseas)) — treated as an outage, threshold \(config.outageThresholdSeconds)s")
        } else if shouldLog {
            NetWatchLog.note("guard wifi still blocking overseas — outage \(outageDuration)s / \(config.outageThresholdSeconds)s")
        }
        // The VPN-restart ladder belongs to backup networks. On the guard network a
        // `vpnDown` phase would be a false alarm, so keep it out of the state.
        vpnDownStart = nil
        phase = .networkDown(since: outageStart ?? Date())
        lastError = "坚守 Wi-Fi 国外不可访问：国内正常（\(domestic)），国外失败（\(overseas)）"
        if config.vpnTestEnabled, !config.vpnAppPath.isEmpty, !guardTunnelKilled,
           !isRestartingVPN, !isSwitching, !isGuardChecking {
            guardTunnelKilled = true
            let appPath = config.vpnAppPath
            Task {
                let killed = await Task.detached {
                    NetWatchProbe.forceKillVPN(appPath: appPath)
                }.value
                NetWatchLog.note("guard outage: killed any openvpn left running on the guard network (ok=\(killed))")
            }
        }
        if shouldSwitch(config: config) {
            needsRecovery = true
            Task { [weak self] in await self?.runSwitch(config: config) }
        }
    }

    /// Grace-then-restart logic for a VPN that is not connected.
    ///
    /// `domestic` tells whether the physical internet is alive. When it is, the
    /// tunnel is not merely "not yet connected" but half-open (its default
    /// route is still installed, which is why only overseas hosts fail), so the
    /// restart escalates to a SIGKILL.
    /// The road abroad is blocked (domestic still works). This is the case the
    /// user described as "重启 OpenVPN（关掉再打开）".
    ///
    /// `overseasBlocked` is true when the overseas URL failed while the domestic
    /// one answered — a half-open tunnel is the most likely cause, so the
    /// restart goes straight to SIGKILL instead of the graceful `--quit`.
    private func handleVPNDown(config: NetWatchConfig, overseasBlocked: Bool, shouldLog: Bool) {
        if vpnDownStart == nil {
            vpnDownStart = Date()
            NetWatchLog.note("overseas blocked detected (domestic ok) — will restart vpn")
        }
        phase = .vpnDown(since: vpnDownStart ?? Date())
        guard !isRestartingVPN else { return }
        guard let vpnDownStart else { return }
        // After a failed restart the watchdog waits out an exponential backoff
        // instead of immediately retrying on the next grace cycle.
        if let vpnRestartBackoffUntil, Date() < vpnRestartBackoffUntil {
            return
        }
        let elapsed = Date().timeIntervalSince(vpnDownStart)
        if shouldLog {
            NetWatchLog.note("overseas blocked \(Int(elapsed))s / \(config.vpnGraceSeconds)s")
        }
        guard elapsed >= Double(config.vpnGraceSeconds) else { return }
        Task { [weak self] in
            guard let self else { return }
            let tunnelUp = await self.restartVPNOnly(config: config, hardFirst: overseasBlocked)
            // Restarting the client cannot fix a network that blocks the VPN server:
            // once the ladder fails on THIS network, walk the rest of the backup list.
            if !tunnelUp {
                await self.escalateToOtherBackups(config: config)
            }
        }
    }

    // MARK: - Actions

    /// Posts the web-authentication credentials configured for `ssid`.
    ///
    /// Returns `nil` when that network has no portal configured (or is not even a
    /// configured backup network) — every caller then behaves exactly as before.
    /// Otherwise `true` means the portal accepted the login (the link still has to
    /// be re-probed to prove it).
    ///
    /// Credentials are looked up under the SSID being joined, so one network's
    /// account is never posted to another network's login page.
    private func tryPortalLogin(ssid: String,
                                reason: String,
                                throttle: Bool = false) async -> Bool? {
        guard let network = config.backupNetwork(for: ssid), network.hasPortalLogin else { return nil }
        if throttle, let last = lastPortalAttempt,
           Date().timeIntervalSince(last) < Self.portalAttemptGap {
            return nil
        }
        guard let password = KeychainStore.loadPortalPassword(ssid: ssid), !password.isEmpty else {
            NetWatchLog.note("portal login skipped (\(reason)): no password saved for \(ssid)")
            return false
        }
        let interface = config.wifiInterface.isEmpty
            ? NetWatchProbe.detectWiFiInterface()
            : config.wifiInterface
        lastPortalAttempt = Date()
        let endpoint = network.portalURL
        let user = network.portalUser
        let result = await Task.detached {
            NetWatchProbe.loginPortal(endpoint: endpoint,
                                      user: user,
                                      password: password,
                                      interface: interface)
        }.value
        NetWatchLog.note("portal login (\(reason)) ssid=\(ssid) ok=\(result.success) msg=\(result.message)")
        return result.success
    }

    /// Same rule as the switch path, applied to the network the machine is on RIGHT
    /// NOW: the SSID is read live and must be a configured backup network with a
    /// portal before any credential is sent, so a portal blip on some other network
    /// never posts these credentials.
    ///
    /// - Returns: the SSID that was signed in to, `nil` when nothing was submitted.
    private func tryPortalLoginForCurrentNetwork(reason: String,
                                                 throttle: Bool) async -> String? {
        guard config.hasAnyPortal else { return nil }
        let interface = config.wifiInterface.isEmpty
            ? NetWatchProbe.detectWiFiInterface()
            : config.wifiInterface
        let live = await Task.detached {
            NetWatchProbe.currentWiFiSSID(interface: interface)
        }.value
        guard let live else {
            NetWatchLog.note("portal login skipped (\(reason)): no Wi-Fi SSID readable")
            return nil
        }
        guard config.backupNetwork(for: live)?.hasPortalLogin == true else {
            NetWatchLog.note("portal login skipped (\(reason)): \(live) has no configured credentials")
            return nil
        }
        return await tryPortalLogin(ssid: live, reason: reason, throttle: throttle) == true ? live : nil
    }

    /// Re-signs a network whose portal expired mid-session.
    ///
    /// `handle` is synchronous (it is the tail of a probe tick), so the sign-in
    /// cannot be awaited there: the state it reports stays 「需要网页登录」 and this
    /// task upgrades it only once the portal actually answers, then re-probes
    /// straight away instead of waiting out the check interval.
    private func attemptPortalLoginFromTick() {
        guard config.hasAnyPortal else { return }
        Task { [weak self] in
            guard let self,
                  await self.tryPortalLoginForCurrentNetwork(reason: "tick", throttle: true) != nil,
                  self.config.enabled else { return }
            lastError = "已自动完成网页认证，等待复检"
            phase = .recovering
            publishStatus()
            checkNow()
        }
    }

    /// Minimum gap between tick-driven portal sign-ins.
    private static let portalAttemptGap: TimeInterval = 120

    /// Failed VPN restarts on the SAME network before the watchdog stops retrying the
    /// client there and walks the whole backup list instead (see `escalateToOtherBackups`).
    /// Three attempts is the point where 「这个网络过不了 VPN」 is a better hypothesis
    /// than 「客户端卡住了」, and the exponential backoff already spaced them out.
    private static let vpnRestartEscalationAttempts = 3

    /// Result of trying ONE backup network (see `attemptBackupNetwork`).
    private struct BackupAttempt {
        let network: BackupNetwork
        let joined: Bool
        /// True when a Wi-Fi password was in the Keychain for this SSID.
        let hasPassword: Bool
        let connectivity: Connectivity
        /// What the web-auth step did during the attempt, phrased for the settings
        /// page's test result. nil when the network needed no portal login.
        var portalNote: String?

        var usable: Bool { joined && connectivity.hasInternet }

        /// Why this network cannot be used, phrased for the log and the webhook.
        /// Empty when the network is usable.
        var failureReason: String {
            if !joined {
                // A missing key is the most common cause and the one the user can
                // fix: joining WITHOUT a password fails outright (networksetup -3900).
                return hasPassword ? "无法连接" : "无法连接（未保存 Wi-Fi 密码）"
            }
            if connectivity.captiveHost != nil {
                return network.hasPortalLogin
                    ? "网页认证未通过（请检查认证账号与密码）"
                    : "需要网页登录"
            }
            return "探测不到外网"
        }
    }

    // MARK: - Wired suspend / resume (R19 / R20)

    /// What re-opening a suspended wired link ended up doing.
    private enum WiredResumeOutcome {
        /// No suspended wired link to resume.
        case nothing
        /// Re-enabled and verified (domestic + overseas through the link).
        case restored
        /// Re-enabled but still broken; re-suspended and left on the backup.
        case keptSuspended
    }

    /// Suspends the wired service that currently owns the default route when the
    /// failover starts on a broken cable — the backup Wi-Fi can only take over
    /// the default route once that wired service is disabled (R19). Returns the
    /// device name when a service was suspended, nil otherwise.
    private func suspendWiredIfNeeded(config: NetWatchConfig) async -> String? {
        guard config.wiredSuspendEnabled else { return nil }
        // A previous attempt in this outage already suspended it.
        if let existing = WiredServiceManager.shared.suspendedWired {
            return existing.device
        }
        let wifi = config.wifiInterface.isEmpty
            ? await Task.detached { NetWatchProbe.detectWiFiInterface() }.value
            : config.wifiInterface
        // Never act when the Wi-Fi device is unknown — that is how a working
        // Wi-Fi would get mistaken for a wired link and disabled.
        guard !wifi.isEmpty else { return nil }
        let primary = await Task.detached { NetWatchProbe.primaryNetworkInterface() }.value
        guard let primary, !primary.isEmpty, primary != wifi else { return nil }
        let serviceName = await Task.detached {
            NetWatchProbe.networkServiceName(forInterface: primary)
        }.value
        guard let serviceName, !serviceName.isEmpty else { return nil }
        let result = await WiredServiceManager.shared.setEnabled(name: serviceName, on: false)
        guard result.ok else {
            NetWatchLog.note("wired service suspend failed (name=\(serviceName)): \(result.error)")
            return nil
        }
        let suspended = WiredServiceManager.Suspended(
            serviceName: serviceName,
            device: primary,
            disabledAt: Date().timeIntervalSince1970)
        WiredServiceManager.shared.suspendedWired = suspended
        NetWatchLog.note("wired service suspended (name=\(serviceName), device=\(primary))")
        return primary
    }

    /// Re-opens the wired service a failover suspended, then proves it reaches
    /// domestic AND overseas on its own (R16, bound to that interface) before
    /// allowing the return-to-guard flow to proceed. A link that still fails is
    /// re-suspended so the backup Wi-Fi keeps the default route (R20).
    private func resumeSuspendedWiredIfAny(config: NetWatchConfig) async -> WiredResumeOutcome {
        guard let suspended = WiredServiceManager.shared.suspendedWired else { return .nothing }
        let on = await WiredServiceManager.shared.setEnabled(name: suspended.serviceName, on: true)
        guard on.ok else {
            NetWatchLog.note("wired service resume failed (name=\(suspended.serviceName)): \(on.error)")
            return .keptSuspended
        }
        NetWatchLog.note("wired service resumed for guard check (name=\(suspended.serviceName), device=\(suspended.device))")
        // The service needs a few seconds for DHCP before a bound request can
        // answer through it; poll up to ~20 s (the same settle time R15 gives a
        // freshly joined link).
        let deadline = Date().addingTimeInterval(20)
        var lastDetail = ""
        while Date() < deadline {
            let reach = await Task.detached {
                NetWatchProbe.testInterface(interface: suspended.device,
                                            overseasURL: config.overseasProbeURL,
                                            domesticURL: config.domesticProbeURL,
                                            bindOverseas: true)
            }.value
            lastDetail = reach.detail
            if reach.ok {
                WiredServiceManager.shared.suspendedWired = nil
                NetWatchLog.note("wired service verified after resume (\(reach.detail))")
                return .restored
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        // Still broken: put it back the way we found it and stay on the backup.
        let off = await WiredServiceManager.shared.setEnabled(name: suspended.serviceName, on: false)
        NetWatchLog.note("wired service re-suspended after failed guard check (name=\(suspended.serviceName), ok=\(off.ok)) \(lastDetail)")
        return .keptSuspended
    }

    /// Hands the suspended wired service back, used on stop / exit. Best effort:
    /// a failed restore is reconciled on the next start().
    private func restoreSuspendedWiredIfAny() {
        guard let suspended = WiredServiceManager.shared.suspendedWired else { return }
        Task {
            let result = await WiredServiceManager.shared.setEnabled(name: suspended.serviceName, on: true)
            if result.ok {
                WiredServiceManager.shared.suspendedWired = nil
                NetWatchLog.note("wired service restored on exit (name=\(suspended.serviceName))")
            } else {
                NetWatchLog.note("wired service restore failed on exit (name=\(suspended.serviceName)): \(result.error)")
            }
        }
    }

    /// Joins ONE backup network, clears its web-auth portal when it has one, and
    /// verifies the link with the same layered probe used everywhere else.
    ///
    /// After joining, the DOMESTIC link must come up. The overseas link is brought
    /// up by the next step (OpenVPN), so only `.noLink` counts as unusable.
    private func attemptBackupNetwork(_ network: BackupNetwork,
                                      interface: String,
                                      keepPoweredOn: Bool) async -> BackupAttempt {
        // Stop the tunnel BEFORE the radio moves, on every path that joins a backup
        // network (failover, guard restore, 「测试连接」). A half-open client keeps the
        // default route onto the OLD network, so the probe below would report the
        // previous path instead of the network being tested.
        await killVPNForNetworkChange(config: config)
        let password = KeychainStore.loadWiFiPassword(ssid: network.ssid) ?? ""
        let joined = await Task.detached {
            NetWatchProbe.joinWiFi(interface: interface,
                                   ssid: network.ssid,
                                   password: password,
                                   keepPoweredOn: keepPoweredOn)
        }.value
        guard joined else {
            return BackupAttempt(network: network, joined: false, hasPassword: !password.isEmpty,
                                 connectivity: .noLink(reason: "join failed"))
        }

        let overseasURL = config.overseasProbeURL
        let domesticURL = config.domesticProbeURL
        var connectivity = Connectivity.noLink(reason: "not probed")
        var portalNote: String?
        var portalTries = 0
        for round in 0..<12 {
            connectivity = await Task.detached {
                NetWatchProbe.probeConnectivity(overseasURL: overseasURL,
                                                domesticURL: domesticURL)
            }.value
            if connectivity.hasInternet { break }
            if connectivity.captiveHost != nil, round < 11 {
                // The portal answers as soon as the link is up; joining alone can
                // never clear it, so sign in and re-probe right away instead of
                // giving up on this network.
                portalTries += 1
                let accepted: Bool
                switch await tryPortalLogin(ssid: network.ssid, reason: "switch") {
                case .some(true):
                    portalNote = "网页认证已通过"
                    accepted = true
                case .some(false):
                    portalNote = "网页认证被拒绝（请检查登录账号与密码）"
                    accepted = false
                case nil:
                    portalNote = "需要网页登录，但该网络未配置认证信息"
                    accepted = false
                }
                // A rejection will not reverse itself a couple of seconds later, and
                // a login page with no credentials behind it never clears. Repeating
                // the POST for every remaining round is how a portal starts locking
                // an account (and burned ~20 s per network for nothing), so stop and
                // let the caller move on. An ACCEPTED sign-in still gets retries:
                // the session can take a moment to install.
                if !accepted || portalTries >= 3 {
                    NetWatchLog.note("portal step ended for \(network.ssid): \(portalNote ?? "") (tries=\(portalTries))")
                    break
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            } else {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        return BackupAttempt(network: network, joined: true, hasPassword: !password.isEmpty,
                             connectivity: connectivity, portalNote: portalNote)
    }

    /// Result of the 「把出国的路打通」 step for one freshly joined network.
    private struct VPNStep {
        let ok: Bool
        /// Phrased for the log and the webhook text.
        let detail: String
    }

    /// Hard-stops OpenVPN before a network change.
    ///
    /// A tunnel left over from the previous network keeps the default route: the
    /// overseas probe then describes the OLD path, and the new network's traffic
    /// can black-hole until the client is restarted. The user's rule is the same —
    /// 切下一个备用之前先 kill OpenVPN。
    private func killVPNForNetworkChange(config: NetWatchConfig) async {
        guard config.vpnTestEnabled, !config.vpnAppPath.isEmpty else { return }
        let killed = await Task.detached {
            NetWatchProbe.forceKillVPN(appPath: config.vpnAppPath)
        }.value
        NetWatchLog.note("vpn killed before joining backup (ok=\(killed))")
    }

    /// Brings the tunnel up on the network that was just joined and proves the
    /// overseas link — this is what turns 「连上了」 into 「能用了」.
    ///
    /// A backup Wi-Fi that carries domestic traffic but can never reach the VPN
    /// server (hotel / office filters) must NOT end the fallback chain, because the
    /// next network might be the one the tunnel works through. When VPN handling is
    /// off, the domestic link alone IS the contract.
    private func bringVPNUp(config: NetWatchConfig, connectivity: Connectivity) async -> VPNStep {
        if connectivity.overseasReachable {
            return VPNStep(ok: true, detail: "国外已可访问，未重启 OpenVPN")
        }
        guard config.vpnTestEnabled, !config.vpnAppPath.isEmpty else {
            return VPNStep(ok: true, detail: "已关闭 VPN 自动处理")
        }
        NetWatchLog.note("switch: domestic up but overseas blocked on the new network, restarting vpn")
        let ok = await Task.detached {
            NetWatchProbe.restartVPN(appPath: config.vpnAppPath,
                                     domesticURL: config.domesticProbeURL,
                                     verifyURL: config.overseasProbeURL,
                                     waitSeconds: config.vpnWaitSeconds,
                                     hardFirst: true)
        }.value
        NetWatchLog.note("switch: vpn restart on the new network ok=\(ok)")
        return VPNStep(
            ok: ok,
            // `launchVPN` refuses to start the client on a link that is not up
            // yet, so the failure text has to cover that case too.
            detail: ok ? "OpenVPN 已重新连接" : "OpenVPN 未能建立（网络未就绪或等待 \(config.vpnWaitSeconds)s）"
        )
    }

    /// Walks the backup list in order and runs the post-switch chain on the first
    /// network that ACTUALLY carries traffic — domestic link plus (when VPN
    /// handling is on) a working road abroad.
    ///
    /// `manual` distinguishes the user's 「立即切换备用网络」 button from an
    /// automatic outage response: a manual switch must not mark the watchdog as
    /// "recovering from an outage", and must not fire the VPN/app chain on the
    /// next tick if it fails.
    private func runSwitch(config: NetWatchConfig, manual: Bool = false) async {
        guard config.enabled, !isSwitching, !isGuardChecking else { return }
        let candidates = config.backupNetworks
        guard !candidates.isEmpty else {
            lastError = "未配置备用 Wi-Fi"
            // A misconfigured watchdog retries on every tick, so this line
            // would otherwise repeat for the whole outage. A manual click
            // always logs; the automatic path logs once per 5 min.
            if manual || lastSkipLogAt.map({ Date().timeIntervalSince($0) >= 300 }) ?? true {
                lastSkipLogAt = Date()
                NetWatchLog.note("switch skipped: no backup network configured")
            }
            return
        }
        isSwitching = true
        defer { isSwitching = false }
        phase = .switching
        lastSwitchAttempt = Date()
        publishStatus()

        // A failover that starts while the default route is on a broken wired
        // link must suspend that wired service first, or the backup Wi-Fi joins
        // but never takes over the default route (R19).
        let suspendedWired = await suspendWiredIfNeeded(config: config)

        let interface = config.wifiInterface.isEmpty
            ? NetWatchProbe.detectWiFiInterface()
            : config.wifiInterface

        // One line per network tried, so a notification says WHY the fallback chain
        // as a whole failed instead of blaming whichever network happens to be first.
        var failures: [String] = []
        var didJoinAny = false

        for (index, network) in candidates.enumerated() {
            NetWatchLog.note("switch attempt \(index + 1)/\(candidates.count) ssid=\(network.ssid) manual=\(manual)")
            // `attemptBackupNetwork` kills OpenVPN before it touches the radio, so a
            // candidate that cannot carry the VPN never inherits the previous
            // candidate's half-open tunnel (user rule: 切下一个备用之前先 kill OpenVPN)。
            let attempt = await attemptBackupNetwork(network,
                                                     interface: interface,
                                                     // Automatic outage: keep the radio on so
                                                     // the next retry — and the next candidate —
                                                     // does not have to power-cycle it.
                                                     keepPoweredOn: !manual)
            // The watchdog may have been switched off while the (blocking) join was
            // running. A finished action must not resurrect a phase or send a
            // message for a disabled watchdog.
            guard self.config.enabled else {
                NetWatchLog.note("switch result discarded: watchdog disabled")
                return
            }
            didJoinAny = didJoinAny || attempt.joined
            guard attempt.usable else {
                failures.append("「\(network.ssid)」\(attempt.failureReason)")
                NetWatchLog.note("switch attempt \(index + 1) unusable: \(attempt.failureReason) (\(attempt.connectivity.detail))")
                continue
            }
            // The link carries traffic. Only the tunnel verdict says whether this
            // network is really the answer — a failure here moves on to the NEXT
            // backup network instead of stopping the chain (that used to be the bug
            // where one VPN-blocking Wi-Fi swallowed the whole fallback list).
            let vpn = await bringVPNUp(config: config, connectivity: attempt.connectivity)
            guard self.config.enabled else {
                NetWatchLog.note("switch result discarded: watchdog disabled")
                return
            }
            if vpn.ok {
                await completeSwitch(attempt: attempt, vpn: vpn, config: config)
                return
            }
            failures.append("「\(network.ssid)」已连上但 \(vpn.detail)")
            NetWatchLog.note("switch attempt \(index + 1) joined but tunnel failed: \(vpn.detail)")
        }

        let summary = failures.joined(separator: "；")
        lastError = "备用网络均不可用：\(summary)"
        phase = .failed(reason: lastError ?? "")
        backoffUntil = Date().addingTimeInterval(300)
        // A chain that LEFT the machine on a backup network (joined, just not
        // working) still has to schedule the return to the guard Wi-Fi: no successful
        // switch armed the timer, and the poll only runs once a deadline exists.
        // Without this the watchdog would sit on the dead fallback until the next
        // successful switch — which is exactly the state a VPN-blocking network causes.
        // `ensure` (not `arm`): this chain re-runs every ~30 min during a long
        // outage and each re-arm pushed a pending deadline out again, so the poll
        // never became due at all (R14).
        if didJoinAny { ensureGuardPollArmed(config: self.config) }
        // Only a MANUAL switch that LEFT the machine on a dead network keeps the
        // recovery flag: an automatic one means the outage is still in progress,
        // and a manual switch that never joined anything left the old association
        // untouched, so its outage is not the watchdog's to resolve.
        if manual, !didJoinAny { needsRecovery = false }
        // A failover that suspended the broken wired link but never joined any
        // backup must hand the wired service back, or the machine is left with no
        // default route at all — the wired is off and no Wi-Fi took its place.
        if !didJoinAny, suspendedWired != nil {
            restoreSuspendedWiredIfAny()
        }
        NetWatchLog.note("switch failed after \(candidates.count) backup network(s): \(summary) (manual=\(manual))")
        let reasonText = outagePhrase(outageDuration)
        let numberedSummary = Self.numberedList(failures)
        await notify(config: config, message: NetWatchMessage(
            kind: didJoinAny ? .networkUnusable : .switchFailed,
            reason: reasonText,
            result: didJoinAny
                ? "\(candidates.count) 个备用 Wi-Fi 都没能真正上网（含 OpenVPN），将在 5 分钟后重试"
                : "加入备用 Wi-Fi 失败，将在 5 分钟后重试",
            detail: "网卡 \(interface)；密码只保存在钥匙串\n各备用网络：\n\(numberedSummary)"))
        publishStatus()
    }

    /// The successful tail of a switch: one network joined, portal cleared, tunnel
    /// verified, so run the rest of the chain (app / webhook) for it.
    private func completeSwitch(attempt: BackupAttempt, vpn: VPNStep, config: NetWatchConfig) async {
        let ssid = attempt.network.ssid
        lastSwitch = Date()
        lastError = nil
        NetWatchLog.note("switch succeeded ssid=\(ssid) layer=\(layerName(attempt.connectivity)) vpn=\(vpn.detail)")
        // Now on the backup network: start the timer that will try to move
        // back to the guard Wi-Fi (if configured).
        armGuardPollIfNeeded(config: self.config)
        // The switch itself completes the outage; the recovery chain (VPN /
        // app / webhook) runs once, here, with the real outage duration.
        needsRecovery = false
        await runRecovery(config: config, connectivity: attempt.connectivity,
                          outageSeconds: outageDuration,
                          switchedTo: ssid,
                          vpnOutcome: vpn)
    }

    /// Runs the post-outage chain once: notification → VPN → app.
    ///
    /// `outageSeconds` and `switchedTo` only feed the notification text; the
    /// actions themselves do not depend on them. `connectivity` decides whether
    /// the VPN actually needs restarting: if the overseas link is already up
    /// (the network itself may be a VPN), nothing is restarted.
    ///
    /// `vpnOutcome` is set by the switch path, which has ALREADY brought the tunnel
    /// up on the new network (and moved on to the next candidate when that failed).
    /// Passing it in stops the chain from churning the VPN app a second time and lets
    /// the notification state the real conclusion instead of 「正在检查 VPN」.
    private func runRecovery(config: NetWatchConfig,
                             connectivity: Connectivity,
                             outageSeconds: Int,
                             switchedTo: String? = nil,
                             vpnOutcome: VPNStep? = nil) async {
        // `self.config`, not the captured copy: it may have been disabled after
        // the action was queued.
        guard self.config.enabled, !isRecovering else { return }
        isRecovering = true
        defer { isRecovering = false }

        // A switch can land on a network that only answers a login page. No
        // automatic step can fix that (the watchdog cannot type credentials),
        // so stop here: restarting the VPN or launching the app would be pure
        // guesswork, and the user needs the login hint instead.
        if let host = connectivity.captiveHost {
            if loginStart == nil { loginStart = Date() }
            phase = .needsLogin(host: host)
            lastError = "网络需要网页登录（\(host)）"
            publishStatus()
            NetWatchLog.note("recovery stopped: captive portal at \(host)")
            if config.notifyOnFailure {
                await notify(config: config, message: NetWatchMessage(
                    kind: .needsLogin,
                    reason: "\(outagePhrase(outageSeconds))，已切换到备用网络",
                    result: "备用网络需要网页登录，自动处理无法恢复，请在浏览器中完成登录",
                    detail: connectivity.detail))
            }
            return
        }

        phase = .recovering
        publishStatus()

        // Notify FIRST, before the VPN restart below. 「网络恢复」must land the
        // moment the link is usable; the kill+relaunch+wait cycle can take a
        // full minute, and waiting for it used to delay the recovery message
        // until long after the network was actually back. Awaited (not fired
        // and forgotten) so it can never arrive after the follow-up message.
        if config.notifyOnSuccess {
            let reason: String
            let result: String
            // With `vpnOutcome` the tunnel verdict is already known, so the message
            // states it; without it the chain is about to run the VPN and can only
            // promise a check.
            let chain = vpnOutcome.map { "，\($0.detail)" }
                ?? (config.vpnTestEnabled ? "，正在检查 VPN" : "")
            if let switchedTo {
                reason = "\(outagePhrase(outageSeconds))，已切换备用网络"
                result = "已切换到备用 Wi-Fi「\(switchedTo)」\(chain)"
            } else if connectivity.overseasReachable {
                reason = "\(outagePhrase(outageSeconds))，现已重新连通"
                result = "网络已自行恢复，未切换网络\(chain)"
            } else {
                reason = "主网络中断 \(outageText(outageSeconds))，国内网络已恢复"
                result = "已重新连通，但国外仍不可达\(chain)"
            }
            NetWatchLog.note("recovery notice (switched=\(switchedTo != nil), down \(outageSeconds)s)")
            await notify(config: config, message: NetWatchMessage(
                kind: .recovered, reason: reason, result: result, detail: connectivity.detail))
        }

        var vpnResult: Bool?
        if let vpnOutcome {
            // Already resolved by the switch loop — restarting the client again here
            // would kill a tunnel that was just proven to work.
            vpnResult = vpnOutcome.ok
        } else if config.vpnTestEnabled {
            if connectivity.overseasReachable {
                vpnResult = true
            } else {
                NetWatchLog.note("overseas still blocked after recovery, restarting vpn")
                // The domestic link just came up, so the blockage is the road
                // abroad: kill the (possibly half-open) client and start over.
                vpnResult = await Task.detached {
                    NetWatchProbe.restartVPN(appPath: config.vpnAppPath,
                                             domesticURL: config.domesticProbeURL,
                                             verifyURL: config.overseasProbeURL,
                                             waitSeconds: config.vpnWaitSeconds,
                                             hardFirst: true)
                }.value
            }
        }

        var appResult: Bool?
        if config.launchAppEnabled, !config.launchAppPath.isEmpty {
            appResult = await Task.detached {
                NetWatchProbe.launchApp(path: config.launchAppPath)
            }.value
        }

        guard self.config.enabled else {
            NetWatchLog.note("recovery result discarded: watchdog disabled")
            return
        }

        lastRecovery = Date()
        let success = (vpnResult ?? true) && (appResult ?? true)
        if success {
            phase = .healthy
            lastError = nil
            vpnDownStart = nil
            vpnRestartFailures = 0
            vpnRestartBackoffUntil = nil
            NetWatchLog.note("recovery chain completed")
        } else {
            phase = .failed(reason: "恢复后 VPN 或 App 启动失败")
            lastError = "恢复后 VPN 或 App 启动失败"
            if vpnResult == false {
                // A failed VPN restart during recovery enters the same backoff
                // ladder as a standalone restart, so the two paths cannot
                // hammer the VPN app together.
                vpnRestartFailures += 1
                let delay = min(30.0 * 60.0, 120.0 * pow(2.0, Double(vpnRestartFailures - 1)))
                vpnRestartBackoffUntil = Date().addingTimeInterval(delay)
            }
        }
        publishStatus()

        // "网络已恢复" already went out BEFORE the chain, so a successful chain
        // needs no second message. Only a failure is worth a follow-up.
        guard !success, config.notifyOnFailure else { return }
        let appName = (config.launchAppPath as NSString).lastPathComponent
            .replacingOccurrences(of: ".app", with: "")
        var results: [String] = []
        if let vpnResult {
            results.append(vpnResult ? "VPN 已连接" : "VPN 连接失败")
        }
        if let appResult {
            results.append(appResult ? "已打开 \(appName)" : "打开 \(appName) 失败")
        }
        await notify(config: config, message: NetWatchMessage(
            kind: vpnResult == false ? .vpnFailed : .recoveryFailed,
            reason: "网络已恢复，但恢复流程未全部完成",
            result: results.isEmpty ? "恢复后 VPN 或 App 启动失败" : Self.numberedList(results),
            detail: connectivity.detail))
    }

    /// Full VPN restart cycle: kill OpenVPN Connect, start it again and wait
    /// for the tunnel. `hardFirst` skips the graceful `--quit` and goes straight
    /// to SIGKILL (used when the tunnel is half-open).
    ///
    /// - Returns: `false` only when a restart was really attempted and the tunnel is
    ///   still blocked. Every "no verdict" path (busy, watchdog turned off mid-way)
    ///   returns `true` so the caller does not escalate on a result it never saw.
    private func restartVPNOnly(config: NetWatchConfig, hardFirst: Bool) async -> Bool {
        guard !isRestartingVPN, !isGuardChecking else { return true }
        isRestartingVPN = true
        defer { isRestartingVPN = false }

        // Some networks block the VPN server itself (hotel / office / filtered
        // Wi-Fi): restarting OpenVPN there can NEVER connect. When a backup
        // Wi-Fi is configured and the machine is on a DIFFERENT Wi-Fi, join the
        // backup network FIRST, then restart the VPN (user rule: 先判断当前是不是
        // 备用网络，不是就先连备用网络，再打开 OpenVPN).
        let backup = await ensureOnBackupNetwork(config: config)
        guard self.config.enabled else {
            NetWatchLog.note("vpn restart aborted: watchdog disabled")
            return true
        }
        if case .moved(let movedSSID) = backup {
            // The backup network may already provide the road abroad (or the
            // join repaired a half-broken link). The overseas link is the
            // ground truth — no need to churn the VPN app in that case.
            let overseas = await Task.detached {
                NetWatchProbe.httpProbe(url: config.overseasProbeURL)
            }.value
            guard self.config.enabled else {
                NetWatchLog.note("vpn restart aborted after switch: watchdog disabled")
                return true
            }
            if overseas.reachable {
                let downSeconds = vpnDownStart.map { Int(Date().timeIntervalSince($0)) } ?? 0
                vpnDownStart = nil
                vpnRestartBackoffUntil = nil
                vpnRestartFailures = 0
                phase = .healthy
                lastError = nil
                NetWatchLog.note("backup network already reaches overseas, vpn restart skipped")
                publishStatus()
                if config.notifyOnSuccess {
                    await notify(config: config, message: NetWatchMessage(
                        kind: .vpnRestored,
                        reason: "国外链接连续 \(max(downSeconds, config.vpnGraceSeconds)) 秒打不开（国内正常）",
                        result: "已切换到备用 Wi-Fi「\(movedSSID)」，国外链接已可访问，未重启 VPN",
                        detail: overseas.summary))
                }
                return true
            }
        }

        phase = .recovering
        publishStatus()
        NetWatchLog.note("vpn restart start (hardFirst=\(hardFirst))")

        let outcome = await Task.detached { () -> (ok: Bool, domestic: Bool) in
            // `restartVPN` already polls the overseas link for `vpnWaitSeconds`
            // after relaunching, so its result IS the verdict — no second wait
            // loop here (that would add 12 s on top of an already long cycle).
            let overseas = NetWatchProbe.restartVPN(appPath: config.vpnAppPath,
                                                    domesticURL: config.domesticProbeURL,
                                                    verifyURL: config.overseasProbeURL,
                                                    waitSeconds: config.vpnWaitSeconds,
                                                    hardFirst: hardFirst)
            // Only when the tunnel did not come up is the domestic side worth
            // checking — it goes into the notification to tell "VPN fault" and
            // "network also broken" apart. BOUND to the physical interface: a
            // half-open tunnel swallows an unbound request, which used to make
            // this line claim the domestic internet was dead as well.
            let domestic = overseas ? false : NetWatchProbe.linkReady(domesticURL: config.domesticProbeURL,
                                                                     waitSeconds: 0).ready
            return (overseas, domestic)
        }.value

        // Same rule as the switch / recovery chain: a restart that was already
        // in flight when the user disabled the watchdog must not flip the phase
        // back to 正常 or send a message.
        guard self.config.enabled else {
            NetWatchLog.note("vpn restart result discarded: watchdog disabled")
            return true
        }

        let ok = outcome.ok
        if ok {
            vpnDownStart = nil
            vpnRestartBackoffUntil = nil
            vpnRestartFailures = 0
            phase = .healthy
            lastError = nil
        } else {
            // Do NOT clear vpnDownStart on failure: with it nil the next tick
            // would restart the grace period and kill the VPN again on every
            // grace cycle, forever. Back off exponentially instead (2, 4, 8 …
            // capped at 30 min) so a broken VPN profile cannot thrash the app.
            vpnRestartFailures += 1
            let delay = min(30.0 * 60.0, 120.0 * pow(2.0, Double(vpnRestartFailures - 1)))
            vpnRestartBackoffUntil = Date().addingTimeInterval(delay)
            phase = .failed(reason: "VPN 重连失败")
            lastError = "VPN 重连失败"
            NetWatchLog.note("vpn restart failed, backoff \(Int(delay))s (attempt \(vpnRestartFailures))")
        }
        NetWatchLog.note("vpn restart \(ok ? "succeeded" : "failed")")
        publishStatus()
        if ok ? config.notifyOnSuccess : config.notifyOnFailure {
            // Name the network move when one happened: "VPN 自己好了" and
            // "先换到备用网络才好了" are different diagnoses for the user.
            let prefix: String
            switch backup {
            case .moved(let ssid):
                prefix = "已先切换到备用 Wi-Fi「\(ssid)」，"
            case .failed:
                prefix = "未能切换到备用 Wi-Fi（\(config.backupNetworks.map { "「\($0.ssid)」" }.joined(separator: "、"))），"
            case .alreadyOn, .skipped:
                prefix = ""
            }
            let result: String
            if ok {
                result = prefix + (hardFirst
                    ? "已强制结束 OpenVPN Connect 进程并重新启动，隧道已恢复"
                    : "已重启 OpenVPN Connect 并重新建立隧道")
            } else if outcome.domestic {
                result = prefix + "多次强制重启后 VPN 仍未连上，但国内网络正常，请手动检查 VPN 账号或服务器"
            } else {
                result = prefix + "多次重启后 VPN 仍未连上，且国内网络也不可用"
            }
            await notify(config: config, message: NetWatchMessage(
                kind: ok ? .vpnRestored : .vpnFailed,
                reason: "国外链接连续 \(config.vpnGraceSeconds) 秒打不开（国内正常）",
                result: result,
                detail: "验证地址 \(config.overseasProbeURL)"))
        }
        return ok
    }

    /// Escalation after the VPN restart ladder failed on the network the machine is
    /// already using: walk the WHOLE backup list instead of hammering the same
    /// network's OpenVPN forever.
    ///
    /// The plain restart path only ever moves to a backup when the machine sits on
    /// some OTHER Wi-Fi (`ensureOnBackupNetwork` answers 「alreadyOn」 and the VPN is
    /// retried in place). On a backup that filters the VPN server that loop has no
    /// exit — the user's rule is 备用1 起不来就 kill 掉试备用2, so after a few
    /// failed attempts the switch chain takes over, and it kills OpenVPN before
    /// every join.
    private func escalateToOtherBackups(config: NetWatchConfig) async {
        guard config.enabled, config.backupNetworks.count >= 2 else { return }
        guard vpnRestartFailures >= Self.vpnRestartEscalationAttempts else { return }
        guard !isSwitching, !isGuardChecking, !isRecovering else { return }
        guard await isOnBackupNetwork(config: config) else { return }

        NetWatchLog.note("vpn restart failed \(vpnRestartFailures)x on the backup network — trying the other backups")
        // Not a user click: a success runs the full recovery chain, and a failure
        // leaves the outage flags alone so the next tick keeps working the problem.
        await runSwitch(config: config, manual: false)
    }

    /// True when the machine is currently associated with one of the backup networks.
    private func isOnBackupNetwork(config: NetWatchConfig) async -> Bool {
        let interface = config.wifiInterface.isEmpty
            ? NetWatchProbe.detectWiFiInterface()
            : config.wifiInterface
        let current = await Task.detached {
            NetWatchProbe.currentWiFiSSID(interface: interface)
        }.value
        guard let current else { return false }
        return config.isBackupSSID(current)
    }

    private func notify(config: NetWatchConfig, message: NetWatchMessage) async {
        guard config.webhookEnabled, !config.webhookURL.isEmpty else { return }
        await NetWatchWebhook.deliver(urlString: config.webhookURL, message: message)
    }

    /// Numbers a list of reasons so a multi-failure notice reads 1/2/3 instead
    /// of one long 分号-separated run.
    private static func numberedList(_ items: [String]) -> String {
        items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }

    /// How the backup-network pre-check ended (see `ensureOnBackupNetwork`). The
    /// payload is the network actually in use afterwards, which is NOT necessarily
    /// the first entry of the list once the fallback order has been walked.
    private enum BackupNetworkOutcome {
        /// No backup configured, or the machine is not on Wi-Fi at all.
        case skipped
        /// Already associated with one of the backup networks.
        case alreadyOn(String)
        /// Joined a backup network on this attempt.
        case moved(String)
        /// A different Wi-Fi was associated but no backup network could be joined;
        /// the VPN restart still runs on the current network (old behaviour).
        case failed
    }

    /// Pre-flight for the VPN restart: is the machine on the backup network?
    ///
    /// 「VPN 断开但国内正常」used to just restart OpenVPN. But some networks
    /// block the VPN server itself (hotel / office / filtered Wi-Fi), so a
    /// restart there can never connect — the rule is「先判断当前是不是备用
    /// 网络，不是就先连备用网络，再打开 OpenVPN」.
    ///
    /// Only a DIFFERENT, currently-associated Wi-Fi triggers a join. A wired
    /// connection or no association at all leaves the network alone: joining a
    /// Wi-Fi would not take over the default route, and churning the radio for
    /// nothing is worse than a plain VPN restart.
    private func ensureOnBackupNetwork(config: NetWatchConfig) async -> BackupNetworkOutcome {
        let candidates = config.backupNetworks
        guard !candidates.isEmpty else { return .skipped }
        guard !isSwitching, !isGuardChecking else { return .skipped }

        let interface = config.wifiInterface.isEmpty
            ? NetWatchProbe.detectWiFiInterface()
            : config.wifiInterface
        let current = await Task.detached {
            NetWatchProbe.currentWiFiSSID(interface: interface)
        }.value

        guard let current else {
            // nil also happens when the SSID is merely REDACTED (no location
            // grant); the switch stays skipped either way — acting on an
            // unreadable SSID could disconnect a working network.
            NetWatchLog.note("vpn pre-check: no Wi-Fi SSID readable (not associated or location permission missing), network untouched")
            return .skipped
        }
        if config.isBackupSSID(current) {
            NetWatchLog.note("vpn pre-check: already on backup ssid=\(current)")
            return .alreadyOn(current)
        }

        isSwitching = true
        defer { isSwitching = false }
        phase = .switching
        publishStatus()

        // Stop the tunnel BEFORE the radio moves. The pre-check exists precisely
        // because the current network cannot carry OpenVPN, and a client that is still
        // half-connected keeps the default route onto that dead path — the overseas
        // probe would then describe the OLD network even after the join, and the VPN
        // restart handed the new network would inherit it.
        await killVPNForNetworkChange(config: config)
        guard self.config.enabled else {
            NetWatchLog.note("vpn pre-check result discarded: watchdog disabled")
            return .failed
        }

        // Preferred order, and a network that cannot be joined is not the end of
        // the pre-check — the next one may be the network the VPN can reach its
        // server through.
        for network in candidates {
            NetWatchLog.note("vpn pre-check: on \(current), joining backup ssid=\(network.ssid)")
            let password = KeychainStore.loadWiFiPassword(ssid: network.ssid) ?? ""
            let joined = await Task.detached {
                NetWatchProbe.joinWiFi(interface: interface,
                                       ssid: network.ssid,
                                       password: password,
                                       keepPoweredOn: true)
            }.value
            guard self.config.enabled else {
                NetWatchLog.note("vpn pre-check result discarded: watchdog disabled")
                return .failed
            }
            guard joined else {
                NetWatchLog.note("vpn pre-check: join backup failed ssid=\(network.ssid)")
                continue
            }
            lastSwitch = Date()
            lastError = nil
            NetWatchLog.note("vpn pre-check: switched \(current) → \(network.ssid)")
            // The VPN is only restarted once the backup link really works, so clear
            // a web-auth portal before handing over to it.
            _ = await tryPortalLogin(ssid: network.ssid, reason: "vpn pre-check")
            // Switching to the backup as part of the VPN pre-check also starts the
            // guard-Wi-Fi return timer.
            armGuardPollIfNeeded(config: self.config)
            return .moved(network.ssid)
        }

        lastError = "无法连接备用 Wi-Fi（\(candidates.map(\.ssid).joined(separator: "、"))）"
        NetWatchLog.note("vpn pre-check: no backup network joined (still on \(current))")
        return .failed
    }

    /// Immediate "network is back" notice for an incident that never reached
    /// the switch / VPN chain: the link returned before the 断网判定 threshold,
    /// or the tunnel reconnected on its own.
    ///
    /// Uses `deliver` (queue on failure): right after a recovery the DNS or a
    /// fresh DHCP lease may still be missing, and dropping the one message that
    /// says "it works again" would be worse than sending it a tick later.
    private func sendRecoveryNotice(config: NetWatchConfig,
                                    seconds: Int,
                                    result: String,
                                    detail: String) {
        guard config.webhookEnabled, !config.webhookURL.isEmpty, config.notifyOnSuccess else { return }
        NetWatchLog.note("recovery notice (down \(seconds)s, no chain)")
        lastRecovery = Date()
        let message = NetWatchMessage(
            kind: .recovered,
            reason: "网络中断 \(outageText(seconds))，现已恢复",
            result: result,
            detail: detail)
        Task { await NetWatchWebhook.deliver(urlString: config.webhookURL, message: message) }
    }

    /// Reports an outage that ENDED while the app was not running (quit,
    /// relaunch, update) — the one recovery no in-process tick can ever see.
    ///
    /// The anchor is reported as a start TIME and never as a duration: the
    /// process cannot know when the link came back, and a 10-minute outage
    /// described as "断网约 9 小时" (the time the app spent closed) would be a
    /// lie. Only the `.overseasOK` verdict triggers it — a link that came back
    /// but still cannot reach abroad is handled by the normal VPN path.
    private func sendStartupRecoveryNotice(config: NetWatchConfig,
                                           anchor: Date,
                                           detail: String) {
        guard config.webhookEnabled, !config.webhookURL.isEmpty, config.notifyOnSuccess else { return }
        let stamp = Self.stampFormatter.string(from: anchor)
        NetWatchLog.note("recovery notice (outage ended while app was not running, anchor \(stamp))")
        lastRecovery = Date()
        let message = NetWatchMessage(
            kind: .recovered,
            reason: "网络已恢复（守护启动时探测正常，上次运行在 \(stamp) 曾检测到断网）",
            result: "启动后未再检测到中断，无需切换网络",
            detail: detail)
        Task { await NetWatchWebhook.deliver(urlString: config.webhookURL, message: message) }
    }

    // MARK: - Guard Wi-Fi return polling

    private enum GuardAttemptOutcome {
        case success(detail: String)
        case failure(detail: String)
        case aborted
    }

    private struct GuardRestoreResult {
        let ok: Bool
        let detail: String
        /// Per-network reasons when the restore walked the backup list and every
        /// candidate failed; empty for the other cases.
        var failures: [String] = []
    }

    /// Starts the timed return-to-guard poll once the watchdog has landed on
    /// the backup Wi-Fi.
    private func armGuardPollIfNeeded(config: NetWatchConfig) {
        guard config.enabled, config.hasGuardWiFi else { return }
        let delay = Double(max(config.guardCheckDelaySeconds, 60))
        guardNextCheckAt = Date().addingTimeInterval(delay)
        NetWatchLog.note("guard poll armed: next attempt in \(Int(delay))s (guard=\(config.guardSSID))")
        publishStatus()
    }

    /// Makes sure a pending return-to-guard deadline EXISTS, without pushing an
    /// existing one further out (R14 — see `docs/netwatch-rules.md`).
    ///
    /// A failed failover chain still has to leave the poll armed (otherwise the
    /// machine sits on a dead backup forever), but re-arming it from "now" on
    /// every retry is how the poll got STARVED: the chain itself retried every
    /// ~30 min (the VPN backoff cap), and each retry pushed the whole 首次回切等待
    /// out again, so the deadline never arrived. A real log (2026-12-31) shows
    /// 「guard poll armed」 six times across a 2.7 h outage and not one guard
    /// attempt: the machine sat on a VPN-blocking backup Wi-Fi the entire time.
    private func ensureGuardPollArmed(config: NetWatchConfig) {
        guard config.enabled, config.hasGuardWiFi else { return }
        guard guardNextCheckAt == nil else { return }
        armGuardPollIfNeeded(config: config)
    }

    /// A recovery makes a stale return deadline due on the next tick (R14).
    ///
    /// 首次回切等待 is the settle time after a FAILOVER, and the chain re-arms it
    /// while it retries. When the network heals on its own (or a rescue link
    /// such as a plugged-in cable appears), nothing cancels that schedule: in a
    /// real log (2026-12-31) the network came back at 09:08 while the deadline
    /// stood at 09:35, so the machine spent another 27 minutes on the rescue
    /// link — with OpenVPN still running — although the guard Wi-Fi it is meant
    /// to use was reachable the whole time. A recovery that no switch completed
    /// means the settle time is already over, so the attempt is due next tick.
    ///
    /// The one thing that still holds it back is 切换冷却 (`switchCooldownSeconds`):
    /// a network change that just happened must not be undone seconds later.
    private func refreshGuardDeadlineAfterRecovery(config: NetWatchConfig) {
        guard config.enabled, config.hasGuardWiFi else { return }
        // Already on the guard Wi-Fi (the label names the PRIMARY interface, so a
        // wired link that merely has the guard SSID associated does not count).
        guard !isOnGuardWiFi(config: config) else { return }
        guard let next = guardNextCheckAt else { return }
        var soon = Date().addingTimeInterval(TimeInterval(max(config.checkIntervalSeconds, 10)))
        if let lastSwitch {
            let cooldownEnd = lastSwitch.addingTimeInterval(Double(config.switchCooldownSeconds))
            if cooldownEnd > soon { soon = cooldownEnd }
        }
        guard next > soon else { return }
        guardNextCheckAt = soon
        NetWatchLog.note("guard poll pulled in after recovery: was \(Int(next.timeIntervalSinceNow))s away, now \(Int(soon.timeIntervalSinceNow))s")
    }

    /// Cold start on a WIRED link also starts the return poll (R17).
    ///
    /// The normal setup is ONE network reachable both ways: the cable and the
    /// guard Wi-Fi are the same LAN, so the settled state on a cable is 「wired
    /// carries the traffic + guard SSID associated + no tunnel」. Nothing used to
    /// arm the poll in that state (`guardNextCheckAt` stays nil until the first
    /// outage), so it was only ever reached by hand — and a tunnel left over from
    /// an earlier rescue stayed up indefinitely. The attempt itself decides what
    /// to do: `performGuardAttempt` quits OpenVPN only after the CABLE proved it
    /// reaches domestic AND overseas on its own (`bindOverseas`, R16), and keeps
    /// the tunnel otherwise.
    ///
    /// Nothing is scheduled once the guard SSID is associated and no tunnel runs:
    /// that IS the settled state, and re-arming there would rejoin the same Wi-Fi
    /// (a link blip) and notify again on every interval.
    private func armGuardPollOnWiredColdStart(config: NetWatchConfig) {
        guard config.enabled, config.hasGuardWiFi else { return }
        // Already idling on the guard Wi-Fi: nothing to check, nothing to scan.
        guard !isOnGuardWiFi(config: config) else { return }
        guard !guardColdStartScanInFlight else { return }
        if let last = lastGuardColdStartScanAt,
           Date().timeIntervalSince(last) < 300 { return }
        guardColdStartScanInFlight = true
        let configuredInterface = config.wifiInterface
        let vpnPath = config.vpnAppPath
        Task { [weak self] in
            let sniff = await Task.detached { () -> (wifi: String, primary: String?, ssid: String?, tunnel: Bool) in
                let wifi = configuredInterface.isEmpty
                    ? NetWatchProbe.detectWiFiInterface()
                    : configuredInterface
                let primary = NetWatchProbe.primaryNetworkInterface()
                let ssid = wifi.isEmpty ? nil : NetWatchProbe.currentWiFiSSID(interface: wifi)
                let tunnel = !vpnPath.isEmpty && NetWatchProbe.processRunning(appPath: vpnPath)
                return (wifi, primary, ssid, tunnel)
            }.value
            guard let self else { return }
            self.guardColdStartScanInFlight = false
            self.lastGuardColdStartScanAt = Date()
            guard self.config.enabled, self.config.hasGuardWiFi, self.guardNextCheckAt == nil else { return }
            // Only a CABLE in charge: a Wi-Fi default route is either the guard
            // itself or a backup, and both already have their own paths.
            guard let primary = sniff.primary, !sniff.wifi.isEmpty, primary != sniff.wifi else { return }
            let associated = sniff.ssid == self.config.guardSSID
            guard !associated || sniff.tunnel else { return }
            NetWatchLog.note("guard poll: wired route \(primary) guard=\(associated ? "associated" : "not associated") ssid=\(sniff.ssid ?? "nil") tunnel=\(sniff.tunnel) → starting the return wait")
            self.armGuardPollIfNeeded(config: self.config)
        }
    }

    /// Called at the end of each probe tick. Only runs on a SETTLED tick so it can
    /// never overlap the outage / switch / VPN recovery chain.
    ///
    /// The gate is deliberately NOT 「phase == 正常」: which network the machine sits
    /// on is a separate question from whether the tunnel works. A backup Wi-Fi that
    /// joins but can never carry OpenVPN leaves the phase at 「失败」, and gating the
    /// poll on 正常 meant the watchdog stayed on that useless network forever and
    /// never tried the guard Wi-Fi again — the user's rule is that a return attempt
    /// happens no matter which backup network is in use.
    private var guardPollPhaseAllows: Bool {
        switch phase {
        case .healthy, .vpnDown, .failed, .needsLogin: return true
        case .disabled, .networkDown, .switching, .recovering: return false
        }
    }

    private func maybeStartGuardAttempt() {
        guard config.enabled, config.hasGuardWiFi else { return }
        guard guardPollPhaseAllows, !needsRecovery else { return }
        // Fresh-start / upgrade cases: no switch event armed the timer, so the
        // poll has to be started from the network the machine happens to be on.
        if guardNextCheckAt == nil {
            if config.backupNetworks.contains(where: { NetWatchNetworkLabel.cached == "Wi-Fi「\($0.ssid)」" }) {
                // The watchdog came up already sitting on a backup Wi-Fi.
                armGuardPollIfNeeded(config: config)
                return
            }
            // Cold start on a cable: the settled state is wired + guard Wi-Fi
            // associated + no tunnel, and only the poll can reach it (R17).
            armGuardPollOnWiredColdStart(config: config)
            return
        }
        guard let next = guardNextCheckAt, Date() >= next else { return }
        startGuardAttempt(config: config, manual: false)
    }

    /// Manual trigger from the settings page (overrides the schedule).
    func attemptGuardNow() {
        guard config.enabled, config.hasGuardWiFi else { return }
        guard !isGuardChecking, !isSwitching,
              !isRestartingVPN, !isRecovering, !needsRecovery else { return }
        if isChecking {
            pendingManualGuardAttempt = true
            NetWatchLog.note("manual guard attempt deferred until the current probe finishes")
            return
        }
        startGuardAttempt(config: config, manual: true)
    }

    private func startGuardAttempt(config: NetWatchConfig, manual: Bool) {
        guard !isGuardChecking, !isSwitching, !isRestartingVPN, !isRecovering else { return }
        guardAttemptGeneration += 1
        let attemptID = guardAttemptGeneration
        activeGuardAttemptGeneration = attemptID
        isGuardChecking = true
        publishStatus()
        NetWatchLog.note("guard attempt start id=\(attemptID) manual=\(manual) guard=\(config.guardSSID)")
        Task { [weak self] in
            await self?.performGuardAttempt(config: config, manual: manual, attemptID: attemptID)
        }
    }

    private func isGuardAttemptValid(guardSSID: String, attemptID: Int) -> Bool {
        activeGuardAttemptGeneration == attemptID
            && config.enabled
            && config.hasGuardWiFi
            && config.guardSSID == guardSSID
    }

    private func scheduleNextGuardCheck(guardSSID: String, attemptID: Int) {
        guard activeGuardAttemptGeneration == attemptID,
              config.enabled, config.hasGuardWiFi, config.guardSSID == guardSSID else { return }
        let interval = Double(max(config.guardCheckIntervalSeconds, 300))
        guardNextCheckAt = Date().addingTimeInterval(interval)
        NetWatchLog.note("guard next check scheduled in \(Int(interval))s")
        publishStatus()
    }

    /// Refreshes the cached "which network am I actually on" label used by the
    /// 「网络」line of every webhook message. Must run off the main actor
    /// (it spawns networksetup/scutil).
    private func refreshNetworkLabel() async -> String {
        let label = await Task.detached { NetWatchProbe.currentNetworkLabel() }.value
        NetWatchNetworkLabel.commit(label)
        return label
    }

    private func performGuardAttempt(config cfg: NetWatchConfig, manual: Bool, attemptID: Int) async {
        defer {
            isGuardChecking = false
            publishStatus()
        }
        let guardSSID = cfg.guardSSID
        guard cfg.enabled, cfg.hasGuardWiFi else { return }
        let interface = cfg.wifiInterface.isEmpty
            ? await Task.detached { NetWatchProbe.detectWiFiInterface() }.value
            : cfg.wifiInterface
        guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return }

        // Which physical network is actually in use? `primaryNetworkInterface`
        // follows the system's service priority (so wired + Wi-Fi reports the
        // one carrying the default route) and skips a utun tunnel. The label is
        // also captured here because it is no longer valid after we start
        // switching networks.
        let snapshot = await Task.detached { () -> (primary: String?, ssid: String?, label: String) in
            let primary = NetWatchProbe.primaryNetworkInterface()
            let ssid = NetWatchProbe.currentWiFiSSID(interface: interface)
            let label = NetWatchProbe.currentNetworkLabel()
            return (primary, ssid, label)
        }.value
        guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return }
        var primary = snapshot.primary
        var currentSSID = snapshot.ssid
        var sourceDescription = snapshot.label
        var usingWiFi = primary == interface

        // R20: a wired link suspended by an earlier failover must be re-opened
        // and proven to reach domestic + overseas before the return proceeds.
        // On success the default route moves back to the wired link, so the
        // snapshot is taken again and the wired branch below takes over.
        switch await resumeSuspendedWiredIfAny(config: cfg) {
        case .restored:
            let fresh = await Task.detached { () -> (primary: String?, ssid: String?, label: String) in
                let primary = NetWatchProbe.primaryNetworkInterface()
                let ssid = NetWatchProbe.currentWiFiSSID(interface: interface)
                let label = NetWatchProbe.currentNetworkLabel()
                return (primary, ssid, label)
            }.value
            primary = fresh.primary
            currentSSID = fresh.ssid
            sourceDescription = fresh.label
            usingWiFi = fresh.primary == interface
            NetWatchLog.note("guard attempt: suspended wired resumed, primary now \(primary ?? "nil")")
        case .keptSuspended:
            // The wired link is still broken: stay on the backup and retry later.
            NetWatchLog.note("guard attempt: suspended wired still broken, staying on backup")
            scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
            return
        case .nothing:
            break
        }
        NetWatchLog.note("guard attempt: manual=\(manual) primary=\(primary ?? "nil") usingWiFi=\(usingWiFi) source=\(sourceDescription) ssid=\(currentSSID ?? "nil") guard=\(guardSSID)")

        if !usingWiFi {
            // Active connection is wired (or none). Only proceed when the WIRED
            // LINK ITSELF is usable for both domestic and overseas access.
            //
            // `bindOverseas: true` is the point: the next step QUITS OpenVPN
            // (guard and tunnel are mutually exclusive), so an unbound overseas
            // request — which is answered through the tunnel — would approve a
            // quit that leaves the machine without the only road abroad it has.
            // That is exactly what the settings page promises: 有线且国内 / 国外
            // 都能正常访问才切回坚守.
            guard let wired = primary else {
                NetWatchLog.note("guard attempt: no active wired/wifi interface, skip")
                scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
                return
            }
            let wiredResult = await Task.detached {
                NetWatchProbe.testInterface(interface: wired,
                                            overseasURL: cfg.overseasProbeURL,
                                            domesticURL: cfg.domesticProbeURL,
                                            bindOverseas: true)
            }.value
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return }
            NetWatchLog.note("guard attempt: wired check ok=\(wiredResult.ok) (\(wiredResult.detail))")
            guard wiredResult.ok else {
                // Wired is the active route but cannot reach outside by itself;
                // switching Wi-Fi alone would not move the default route, and
                // quitting the tunnel would cut the only road abroad. Wait.
                NetWatchLog.note("guard attempt: wired in use but not usable on its own, next check later")
                scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
                return
            }
        } else {
            guard let ssid = currentSSID else {
                NetWatchLog.note("guard attempt: Wi-Fi SSID unreadable (not associated or missing location permission), skip")
                scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
                return
            }
            if ssid == guardSSID || cfg.isBackupSSID(ssid) {
                // Either already on the guard network or on one of the backup ones:
                // both lead to the guard verification below.
            } else {
                NetWatchLog.note("guard attempt: on another Wi-Fi \(ssid), skip")
                scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
                return
            }
        }

        let joinNeeded = !(usingWiFi && currentSSID == guardSSID)
        let outcome = await tryReturnToGuard(config: cfg,
                                             interface: interface,
                                             guardSSID: guardSSID,
                                             joinNeeded: joinNeeded,
                                             wiredContext: !usingWiFi,
                                             sourceDescription: sourceDescription,
                                             attemptID: attemptID)
        switch outcome {
        case .aborted:
            NetWatchLog.note("guard attempt aborted (config changed or watchdog disabled)")
            return
        case .success(let detail):
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return }
            await completeGuardReturn(config: cfg,
                                      detail: detail,
                                      sourceDescription: sourceDescription,
                                      manual: manual,
                                      wiredContext: !usingWiFi,
                                      didJoin: joinNeeded,
                                      attemptID: attemptID)
        case .failure(let detail):
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return }
            let wiredContext = !usingWiFi
            NetWatchLog.note("guard attempt failed: \(detail) → \(wiredContext ? "keeping the wired link, no backup switch" : "restoring backup Wi-Fi + OpenVPN")")
            let restore: GuardRestoreResult
            if wiredContext, let wired = primary {
                restore = await settleWiredAfterFailedGuardAttempt(config: cfg,
                                                                  interface: wired,
                                                                  attemptID: attemptID)
            } else if wiredContext {
                restore = GuardRestoreResult(ok: false, detail: "没有活动网卡，无法保留有线连接")
            } else {
                restore = await restoreBackupAndVPN(config: cfg,
                                                    interface: interface,
                                                    attemptID: attemptID)
            }
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else {
                NetWatchLog.note("guard restore result discarded (watchdog disabled/config changed)")
                return
            }
            if restore.ok {
                phase = .healthy
                lastError = nil
                vpnDownStart = nil
                vpnRestartFailures = 0
                vpnRestartBackoffUntil = nil
                NetWatchLog.note("guard restore completed: \(restore.detail)")
            } else {
                phase = .failed(reason: wiredContext
                    ? "切回坚守 Wi-Fi 失败，且有线网络当前不可用"
                    : "切回坚守 Wi-Fi 失败，且恢复备用网络未成功")
                lastError = wiredContext
                    ? "切回坚守 Wi-Fi 失败；有线网络不可用：\(restore.detail)"
                    : "切回坚守 Wi-Fi 失败；恢复备用网络失败：\(restore.detail)"
                NetWatchLog.note("guard restore failed: \(restore.detail)")
            }
            scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
            let nextLabel = guardNextCheckAt.map { Self.stampFormatter.string(from: $0) } ?? "未安排"
            let networkLabel = await refreshNetworkLabel()
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return }
            publishStatus()
            if cfg.notifyOnFailure {
                let vpnAuto = cfg.vpnTestEnabled && !cfg.vpnAppPath.isEmpty
                let restoreText: String
                if wiredContext {
                    // The cable was working when the attempt started; there is
                    // nothing to restore by leaving it (R18).
                    restoreText = "未切换备用网络（保持有线）：\(restore.detail)"
                } else if restore.ok {
                    restoreText = vpnAuto
                        ? "已切回备用 Wi-Fi 并重新打开 OpenVPN（\(restore.detail)）"
                        : "已切回备用 Wi-Fi（\(restore.detail)）"
                } else {
                    restoreText = "恢复备用网络未完全成功：\(restore.detail)"
                }
                let reasons = restore.failures.isEmpty
                    ? ""
                    : "\n\(Self.numberedList(restore.failures))"
                await notify(config: cfg, message: NetWatchMessage(
                    kind: .guardFailed,
                    reason: "\(manual ? "手动" : "定时")尝试切回坚守 Wi-Fi「\(guardSSID)」失败（原网络：\(sourceDescription)）",
                    result: "\(detail)；\(restoreText)；下次检查 \(nextLabel)",
                    detail: "当前网络：\(networkLabel)\(reasons)"))
            }
        }
    }

    /// Quits OpenVPN (the guard network never runs it), joins the guard Wi-Fi
    /// when needed, verifies the association, then tests domestic + overseas
    /// access bound to the guard interface.
    private func tryReturnToGuard(config cfg: NetWatchConfig,
                                  interface: String,
                                  guardSSID: String,
                                  joinNeeded: Bool,
                                  wiredContext: Bool,
                                  sourceDescription: String,
                                  attemptID: Int) async -> GuardAttemptOutcome {
        if !cfg.vpnAppPath.isEmpty {
            let quitOK = await Task.detached {
                NetWatchProbe.quitVPN(appPath: cfg.vpnAppPath)
            }.value
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return .aborted }
            NetWatchLog.note("guard attempt: quit vpn ok=\(quitOK)")
            if !quitOK {
                return .failure(detail: "无法退出 OpenVPN（当前仍可能在使用\(sourceDescription)）")
            }
        }
        if joinNeeded {
            let password = KeychainStore.loadWiFiPassword(ssid: guardSSID) ?? ""
            let joined = await Task.detached {
                NetWatchProbe.joinWiFi(interface: interface,
                                       ssid: guardSSID,
                                       password: password,
                                       keepPoweredOn: true)
            }.value
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return .aborted }
            NetWatchLog.note("guard attempt: join guard ssid=\(guardSSID) ok=\(joined)")
            if !joined {
                return .failure(detail: "退出 OpenVPN 后无法连接坚守 Wi-Fi「\(guardSSID)」")
            }
        }
        // Confirm the association again before testing: the test below is
        // bound to this interface and only proves the guard network works if
        // the guard SSID is really active.
        let verifiedSSID = await Task.detached {
            NetWatchProbe.currentWiFiSSID(interface: interface)
        }.value
        guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return .aborted }
        guard verifiedSSID == guardSSID else {
            NetWatchLog.note("guard attempt: association not confirmed (current=\(verifiedSSID ?? "nil"))")
            return .failure(detail: "未能确认已关联坚守 Wi-Fi「\(guardSSID)」（当前关联：\(verifiedSSID ?? "未知")）")
        }
        let actionText = joinNeeded
            ? "已退出 OpenVPN 并切换到坚守 Wi-Fi「\(guardSSID)」"
            : "已退出 OpenVPN，当前已在坚守 Wi-Fi「\(guardSSID)」"
        if wiredContext {
            // Wired is the active network: the rule is guard Wi-Fi OR wired
            // working for domestic + overseas. Association with the guard
            // Wi-Fi is already confirmed above; now test the current default
            // route (wired, after quitting OpenVPN) without requiring the
            // guard Wi-Fi itself to independently reach overseas sites.
            let overall = await Task.detached {
                NetWatchProbe.currentPathReachable(overseasURL: cfg.overseasProbeURL,
                                                   domesticURL: cfg.domesticProbeURL)
            }.value
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return .aborted }
            NetWatchLog.note("guard attempt: wired current path ok=\(overall.ok) (\(overall.detail))")
            if overall.ok {
                return .success(detail: "\(actionText)；当前有线网络国内/国外测试通过（\(overall.detail)）")
            }
            return .failure(detail: "\(actionText)，但退出 OpenVPN 后有线网络国内/国外测试失败（\(overall.detail)）")
        }
        let reach = await Task.detached {
            NetWatchProbe.testInterface(interface: interface,
                                        overseasURL: cfg.overseasProbeURL,
                                        domesticURL: cfg.domesticProbeURL,
                                        bindOverseas: true,
                                        attempts: 3)
        }.value
        guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return .aborted }
        NetWatchLog.note("guard attempt: guard connectivity ok=\(reach.ok) (\(reach.detail))")
        if reach.ok {
            // The guard network itself answers; also prove the machine's
            // default route works after quitting OpenVPN.
            let overall = await Task.detached {
                NetWatchProbe.currentPathReachable(overseasURL: cfg.overseasProbeURL,
                                                   domesticURL: cfg.domesticProbeURL)
            }.value
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return .aborted }
            NetWatchLog.note("guard attempt: current path ok=\(overall.ok) (\(overall.detail))")
            if overall.ok {
                return .success(detail: "\(actionText)；坚守 Wi-Fi 国内/国外测试通过（\(reach.detail)）；当前默认路由正常（\(overall.detail)）")
            }
            return .failure(detail: "\(actionText)，但退出 OpenVPN 后当前默认路由不通（\(overall.detail)）")
        }
        return .failure(detail: "\(actionText)，但坚守 Wi-Fi 国内/国外测试失败（\(reach.detail)）")
    }

    private func completeGuardReturn(config cfg: NetWatchConfig,
                                     detail: String,
                                     sourceDescription: String,
                                     manual: Bool,
                                     wiredContext: Bool,
                                     didJoin: Bool,
                                     attemptID: Int) async {
        // Refresh the network label BEFORE publishing / notifying so the
        // 「当前网络」 line names the network really in use now.
        let networkLabel = await refreshNetworkLabel()
        guard isGuardAttemptValid(guardSSID: cfg.guardSSID, attemptID: attemptID) else {
            NetWatchLog.note("guard return result discarded (watchdog disabled/config changed)")
            return
        }
        guardNextCheckAt = nil
        if didJoin { lastSwitch = Date() }
        phase = .healthy
        lastError = nil
        vpnDownStart = nil
        vpnRestartFailures = 0
        vpnRestartBackoffUntil = nil
        NetWatchLog.note("guard return succeeded: current network=\(networkLabel) \(detail)")
        publishStatus()
        guard cfg.notifyOnSuccess else { return }
        let actionText: String
        if wiredContext {
            actionText = "\(sourceDescription)仍在使用；已退出 OpenVPN，Wi-Fi 已切回坚守「\(cfg.guardSSID)」"
        } else if didJoin {
            actionText = "已退出 OpenVPN，已从\(sourceDescription)切回坚守 Wi-Fi「\(cfg.guardSSID)」"
        } else {
            actionText = "已退出 OpenVPN，当前已在坚守 Wi-Fi「\(cfg.guardSSID)」"
        }
        await notify(config: cfg, message: NetWatchMessage(
            kind: .guardRestored,
            reason: "\(manual ? "手动" : "定时")尝试切回坚守 Wi-Fi（原网络：\(sourceDescription)）",
            result: "\(actionText)，国内 / 国外访问正常，已停止自动回切",
            detail: "当前网络：\(networkLabel)；\(detail)"))
    }

    /// A failed guard return that started from a CABLE keeps the cable (R18).
    ///
    /// The machine was working when the attempt started, the cable had already
    /// proved it reaches domestic AND overseas on its own (the precheck in
    /// `performGuardAttempt`), and the attempt itself only ever QUITS the tunnel.
    /// Walking the backup list here — the Wi-Fi path's repair — would abandon a
    /// working link, join a Wi-Fi and relaunch a tunnel that is not needed: the
    /// user loses a good connection for minutes because of a Wi-Fi association
    /// problem.
    ///
    /// The only case that needs a repair is 「退出隧道后这条线自己出不去」
    /// (the overseas precheck passed on a transient, or the cable dropped right
    /// after). The tunnel then has to come back ON THIS CABLE, never on another
    /// network — and only when the unbound probe proves it is really needed.
    private func settleWiredAfterFailedGuardAttempt(config cfg: NetWatchConfig,
                                                    interface wired: String,
                                                    attemptID: Int) async -> GuardRestoreResult {
        let stillOK = await Task.detached {
            NetWatchProbe.testInterface(interface: wired,
                                        overseasURL: cfg.overseasProbeURL,
                                        domesticURL: cfg.domesticProbeURL,
                                        bindOverseas: true)
        }.value
        guard isGuardAttemptValid(guardSSID: cfg.guardSSID, attemptID: attemptID) else {
            return GuardRestoreResult(ok: false, detail: "守护已关闭或配置已变化")
        }
        if stillOK.ok {
            NetWatchLog.note("guard attempt: wired still usable on its own after the failed attempt (\(stillOK.detail))")
            return GuardRestoreResult(ok: true, detail: "有线网络本身仍可访问国内外（\(stillOK.detail)）")
        }
        // The cable alone no longer answers abroad. If the road abroad still
        // works unbound (a tunnel that is still up), nothing is broken and
        // relaunching would only tear down a working connection.
        let overseas = await Task.detached {
            NetWatchProbe.httpProbe(url: cfg.overseasProbeURL).reachable
        }.value
        guard isGuardAttemptValid(guardSSID: cfg.guardSSID, attemptID: attemptID) else {
            return GuardRestoreResult(ok: false, detail: "守护已关闭或配置已变化")
        }
        if overseas {
            NetWatchLog.note("guard attempt: wired alone fails but overseas still reachable, leaving the tunnel as is")
            return GuardRestoreResult(ok: true, detail: "有线网络本身不通国外，但国外链接当前仍可访问")
        }
        guard cfg.vpnTestEnabled, !cfg.vpnAppPath.isEmpty else {
            return GuardRestoreResult(ok: false,
                                      detail: "有线网络国内 / 国外测试失败（\(stillOK.detail)），未开启 VPN 自动处理")
        }
        let relaunched = await Task.detached {
            NetWatchProbe.restartVPN(appPath: cfg.vpnAppPath,
                                     domesticURL: cfg.domesticProbeURL,
                                     verifyURL: cfg.overseasProbeURL,
                                     waitSeconds: cfg.vpnWaitSeconds)
        }.value
        guard isGuardAttemptValid(guardSSID: cfg.guardSSID, attemptID: attemptID) else {
            return GuardRestoreResult(ok: false, detail: "守护已关闭或配置已变化")
        }
        NetWatchLog.note("guard attempt: vpn relaunched on the wired link ok=\(relaunched)")
        return GuardRestoreResult(
            ok: relaunched,
            detail: relaunched
                ? "已在有线网络上重新打开 OpenVPN"
                : "有线网络国内 / 国外测试失败，且 OpenVPN 未能重新建立（\(stillOK.detail)）")
    }

    /// Restores the pre-attempt state after a failed guard return: walk the backup
    /// list with the SAME contract a failover uses — a network counts only when it
    /// carries traffic and the tunnel comes up on it — and stop at the first one that
    /// really works.
    ///
    /// Joining alone used to end this loop, so a backup that associates but cannot
    /// reach anything (or cannot carry OpenVPN) was reported as 「已切回备用 Wi-Fi」
    /// and OpenVPN was launched on top of a dead link. Because the guard network was
    /// already left at this point, that also silently parked the machine on the worst
    /// available network.
    private func restoreBackupAndVPN(config cfg: NetWatchConfig,
                                     interface: String,
                                     attemptID: Int) async -> GuardRestoreResult {
        let candidates = cfg.backupNetworks
        guard !candidates.isEmpty else {
            return GuardRestoreResult(ok: false, detail: "未配置备用 Wi-Fi")
        }
        // Guard and OpenVPN are mutually exclusive, so the client is already stopped,
        // and `attemptBackupNetwork` kills it before every join anyway.
        var landedSSID = ""
        var landedUsable = false
        var vpnDetail = "已关闭 VPN 自动处理"
        /// Why the network in `landedSSID` is not usable; set on the same
        /// iteration that sets `landedSSID`, so the failure message never
        /// repeats a previous candidate's stale VPN verdict.
        var landedFailReason = ""
        var failures: [String] = []
        for network in candidates {
            // `attemptBackupNetwork` joins, signs in to that network's web portal and
            // probes the link, so no separate portal step is needed here.
            let attempt = await attemptBackupNetwork(network,
                                                     interface: interface,
                                                     keepPoweredOn: true)
            guard isGuardAttemptValid(guardSSID: cfg.guardSSID, attemptID: attemptID) else {
                return GuardRestoreResult(ok: false, detail: "守护已关闭或配置已变化")
            }
            guard attempt.joined else {
                failures.append("「\(network.ssid)」\(attempt.failureReason)")
                NetWatchLog.note("guard restore: join backup failed ssid=\(network.ssid), trying next")
                continue
            }
            landedSSID = network.ssid
            lastSwitch = Date()
            guard attempt.usable else {
                landedFailReason = attempt.failureReason
                failures.append("「\(network.ssid)」\(attempt.failureReason)")
                NetWatchLog.note("guard restore: joined but unusable ssid=\(network.ssid) (\(attempt.connectivity.detail)), trying next")
                continue
            }
            let vpn = await bringVPNUp(config: cfg, connectivity: attempt.connectivity)
            guard isGuardAttemptValid(guardSSID: cfg.guardSSID, attemptID: attemptID) else {
                return GuardRestoreResult(ok: false, detail: "守护已关闭或配置已变化")
            }
            landedUsable = vpn.ok
            vpnDetail = vpn.detail
            guard vpn.ok else {
                landedFailReason = vpn.detail
                failures.append("「\(network.ssid)」已连上但 \(vpn.detail)")
                NetWatchLog.note("guard restore: joined but tunnel failed ssid=\(network.ssid) (\(vpn.detail)), trying next")
                continue
            }
            NetWatchLog.note("guard restore: backup ssid=\(network.ssid) carries traffic, vpn=\(vpn.detail)")
            break
        }
        guard !landedSSID.isEmpty else {
            // Never start OpenVPN while the machine may still be on the guard
            // Wi-Fi (guard and OpenVPN are mutually exclusive). The next
            // scheduled attempt will retry both steps.
            NetWatchLog.note("guard restore: no backup network joined, VPN not relaunched")
            return GuardRestoreResult(
                ok: false,
                detail: "无法切回备用 Wi-Fi，未重新打开 OpenVPN",
                failures: failures)
        }
        guard landedUsable else {
            // The machine IS back on a backup network (off the guard one, which is the
            // safety-critical part), but nothing actually works there — do not claim a
            // clean restore, and do not churn OpenVPN on a dead link.
            return GuardRestoreResult(
                ok: false,
                detail: "已切回备用 Wi-Fi「\(landedSSID)」，但\(landedFailReason)",
                failures: failures)
        }
        let detail = "备用 Wi-Fi「\(landedSSID)」已连接；\(vpnDetail)"
        return GuardRestoreResult(ok: true, detail: detail)
    }

    // MARK: - Wake

    /// Re-anchors the heartbeat clock after the Mac wakes from sleep.
    ///
    /// A repeating `Timer` does NOT fire during sleep and coalesces the missed
    /// fires into one on wake, so `heartbeatClock` could be hours stale: the
    /// heartbeat would then be due immediately (one notification right after
    /// waking, often in the middle of the night) and, if the tick after it was
    /// interrupted, the cadence was lost for the rest of the session. Treating
    /// the wake as a fresh anchor keeps the interval honest — one heartbeat per
    /// interval of AWAKE time, never a burst on wake.
    ///
    /// The clock is only re-anchored, not the whole state: a real outage that
    /// started before the sleep must be detected normally by the probe this
    /// wake triggers.
    private func handleWake() {
        guard config.enabled, timer != nil else { return }
        let now = Date()
        let gap = heartbeatClock.map { now.timeIntervalSince($0) } ?? 0
        NetWatchLog.note("woke from sleep, heartbeat anchor reset (gap \(Int(gap))s)")
        heartbeatClock = now
        heartbeatRetryAt = nil
        heartbeatSkippedReason = nil
        // Probe right away: the network almost always changed while asleep
        // (Wi-Fi re-associated, VPN dropped), and waiting a full check
        // interval would report a stale "正常".
        checkNow()
    }

    // MARK: - Timer

    private func scheduleTimer() {
        timer?.invalidate()
        let interval = TimeInterval(max(config.checkIntervalSeconds, 10))
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            // Bind strongly first: capturing the weak `self` var directly inside
            // the concurrently-executing Task is a Swift 6 error. The timer fires
            // on RunLoop.main, so this hop is only to satisfy actor isolation.
            guard let self else { return }
            Task { @MainActor in self.checkNow() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .suddenTerminationDisabled],
            reason: "NetWatch network watchdog")
    }

    private func endActivity() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func publishStatus() {
        onStatusChanged?()
        NotificationCenter.default.post(name: .netWatchStatusChanged, object: nil)
    }
}
