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
    /// Throttles the "backupSSID empty" skip line during a long outage.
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
    /// When the current captcha-free 「需要网页登录」 period began. Feeds the
    /// duration of the recovery notice — a portal visit is an outage from the
    /// user's point of view even though no action can fix it.
    private var loginStart: Date?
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
            || previous.backupSSID != sanitized.backupSSID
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
                    // A recovery task may have just been queued by handle();
                    // only a settled, healthy tick can start a manual attempt.
                    if self.phase == .healthy, !self.needsRecovery {
                        self.startGuardAttempt(config: self.config, manual: true)
                    } else {
                        NetWatchLog.note("manual guard attempt skipped: current tick is not healthy")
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
    ///   localOnly   → 国内通、国外不通：只重启 OpenVPN，不动网络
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
            outageStart = nil
            loginStart = nil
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
                    sendRecoveryNotice(config: config,
                                       seconds: downSeconds,
                                       result: outage > 0
                                           ? "网络已自行恢复，未触发备用网络切换"
                                           : (portalDown > 0
                                              ? "网页登录已完成，网络恢复"
                                              : (vpnRestartFailures > 0
                                                 ? "国外链接已恢复（此前 VPN 重启未成功）"
                                                 : "国外链接已恢复，VPN 未重启")),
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

        case .noLink(let reason):
            // Not even the domestic internet works. Do not call any API yet —
            // this is the "switch to the backup line, then bring the VPN up"
            // road, which is exactly what runSwitch() does.
            if shouldLog {
                NetWatchLog.note("no link (\(reason)) → backup network path")
            }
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
            await self?.restartVPNOnly(config: config, hardFirst: overseasBlocked)
        }
    }

    // MARK: - Actions

    /// Joins the backup Wi-Fi and runs the post-switch chain.
    ///
    /// `manual` distinguishes the user's 「立即切换备用网络」 button from an
    /// automatic outage response: a manual switch must not mark the watchdog as
    /// "recovering from an outage", and must not fire the VPN/app chain on the
    /// next tick if it fails.
    private func runSwitch(config: NetWatchConfig, manual: Bool = false) async {
        guard config.enabled, !isSwitching, !isGuardChecking else { return }
        guard !config.backupSSID.isEmpty else {
            lastError = "未配置备用 Wi-Fi"
            // A misconfigured watchdog retries on every tick, so this line
            // would otherwise repeat for the whole outage. A manual click
            // always logs; the automatic path logs once per 5 min.
            if manual || lastSkipLogAt.map({ Date().timeIntervalSince($0) >= 300 }) ?? true {
                lastSkipLogAt = Date()
                NetWatchLog.note("switch skipped: backupSSID empty")
            }
            return
        }
        isSwitching = true
        defer { isSwitching = false }
        phase = .switching
        lastSwitchAttempt = Date()
        publishStatus()
        NetWatchLog.note("switching to backup ssid=\(config.backupSSID) manual=\(manual)")

        let password = KeychainStore.loadWiFiPassword(ssid: config.backupSSID) ?? ""
        let interface = config.wifiInterface.isEmpty
            ? NetWatchProbe.detectWiFiInterface()
            : config.wifiInterface
        let joined = await Task.detached {
            NetWatchProbe.joinWiFi(interface: interface,
                                   ssid: config.backupSSID,
                                   password: password,
                                   // Automatic outage: keep the radio on so the
                                   // next retry does not have to power-cycle it.
                                   keepPoweredOn: !manual)
        }.value

        // The watchdog may have been switched off while the (blocking) join was
        // running. A finished action must not resurrect a phase or send a
        // message for a disabled watchdog.
        guard self.config.enabled else {
            NetWatchLog.note("switch result discarded: watchdog disabled")
            return
        }

        guard joined else {
            lastError = "无法连接备用 Wi-Fi \(config.backupSSID)"
            phase = .failed(reason: lastError ?? "")
            backoffUntil = Date().addingTimeInterval(300)
            // Only a MANUAL switch clears the recovery flag: an automatic one
            // means the outage is still in progress, so the flag must survive
            // or the VPN/app chain would be silently skipped when the network
            // eventually comes back on its own.
            if manual { needsRecovery = false }
            NetWatchLog.note("switch failed: \(lastError ?? "") (manual=\(manual))")
            await notify(config: config, message: NetWatchMessage(
                kind: .switchFailed,
                reason: "主网络中断 \(outageText(outageDuration))",
                result: "加入备用 Wi-Fi「\(config.backupSSID)」失败，将在 5 分钟后重试",
                detail: "网卡 \(interface)"))
            publishStatus()
            return
        }

        // Verify with the same layered probe: after joining the backup network,
        // the domestic link must come up. The overseas link is brought up by the
        // next step (OpenVPN), so only `.noLink` counts as a failed switch.
        var connectivity = Connectivity.noLink(reason: "not probed")
        for _ in 0..<12 {
            connectivity = await Task.detached {
                NetWatchProbe.probeConnectivity(overseasURL: config.overseasProbeURL,
                                                domesticURL: config.domesticProbeURL)
            }.value
            if connectivity.hasInternet { break }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }

        guard self.config.enabled else {
            NetWatchLog.note("switch verification discarded: watchdog disabled")
            return
        }

        guard connectivity.hasInternet else {
            let why = connectivity.captiveHost != nil ? "需要网页登录" : "探测不到外网"
            lastError = "已连接 \(config.backupSSID)，但\(why)"
            phase = .failed(reason: lastError ?? "")
            backoffUntil = Date().addingTimeInterval(300)
            if manual {
                // The user is still on a broken network and expects the
                // watchdog to keep trying; the outage is real.
                needsRecovery = true
            }
            NetWatchLog.note("switch joined but network unreachable: \(connectivity.detail)")
            await notify(config: config, message: NetWatchMessage(
                kind: .networkUnusable,
                reason: "主网络中断 \(outageText(outageDuration))，需要切换备用网络",
                result: "已加入备用 Wi-Fi「\(config.backupSSID)」，但\(why)，将在 5 分钟后重试",
                detail: connectivity.detail))
            publishStatus()
            return
        }

        lastSwitch = Date()
        lastError = nil
        NetWatchLog.note("switch succeeded ssid=\(config.backupSSID) layer=\(layerName(connectivity))")
        // Now on the backup network: start the timer that will try to move
        // back to the guard Wi-Fi (if configured).
        armGuardPollIfNeeded(config: self.config)
        // The switch itself completes the outage; the recovery chain (VPN /
        // app / webhook) runs once, here, with the real outage duration.
        needsRecovery = false
        await runRecovery(config: config, connectivity: connectivity,
                          outageSeconds: outageDuration,
                          switchedTo: config.backupSSID)
    }

    /// Runs the post-outage chain once: notification → VPN → app.
    ///
    /// `outageSeconds` and `switchedTo` only feed the notification text; the
    /// actions themselves do not depend on them. `connectivity` decides whether
    /// the VPN actually needs restarting: if the overseas link is already up
    /// (the network itself may be a VPN), nothing is restarted.
    private func runRecovery(config: NetWatchConfig,
                             connectivity: Connectivity,
                             outageSeconds: Int,
                             switchedTo: String? = nil) async {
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
                    reason: "主网络中断 \(outageText(outageSeconds))，已切换到备用网络",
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
            let chain = config.vpnTestEnabled ? "，正在检查 VPN" : ""
            if let switchedTo {
                reason = "主网络中断 \(outageText(outageSeconds))，已切换备用网络"
                result = "已切换到备用 Wi-Fi「\(switchedTo)」\(chain)"
            } else if connectivity.overseasReachable {
                reason = "网络中断 \(outageText(outageSeconds))，现已重新连通"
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
        if config.vpnTestEnabled {
            if connectivity.overseasReachable {
                vpnResult = true
            } else {
                NetWatchLog.note("overseas still blocked after recovery, restarting vpn")
                // The domestic link just came up, so the blockage is the road
                // abroad: kill the (possibly half-open) client and start over.
                vpnResult = await Task.detached {
                    NetWatchProbe.restartVPN(appPath: config.vpnAppPath,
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
            result: results.isEmpty ? "恢复后 VPN 或 App 启动失败" : results.joined(separator: "；"),
            detail: connectivity.detail))
    }

    /// Full VPN restart cycle: kill OpenVPN Connect, start it again and wait
    /// for the tunnel. `hardFirst` skips the graceful `--quit` and goes straight
    /// to SIGKILL (used when the tunnel is half-open).
    private func restartVPNOnly(config: NetWatchConfig, hardFirst: Bool) async {
        guard !isRestartingVPN, !isGuardChecking else { return }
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
            return
        }
        if case .moved = backup {
            // The backup network may already provide the road abroad (or the
            // join repaired a half-broken link). The overseas link is the
            // ground truth — no need to churn the VPN app in that case.
            let overseas = await Task.detached {
                NetWatchProbe.httpProbe(url: config.overseasProbeURL)
            }.value
            guard self.config.enabled else {
                NetWatchLog.note("vpn restart aborted after switch: watchdog disabled")
                return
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
                        result: "已切换到备用 Wi-Fi「\(config.backupSSID)」，国外链接已可访问，未重启 VPN",
                        detail: overseas.summary))
                }
                return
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
                                                    verifyURL: config.overseasProbeURL,
                                                    waitSeconds: config.vpnWaitSeconds,
                                                    hardFirst: hardFirst)
            // Only when the tunnel did not come up is the domestic side worth
            // checking — it goes into the notification to tell "VPN fault" and
            // "network also broken" apart.
            let domestic = overseas ? false : NetWatchProbe.httpProbe(url: config.domesticProbeURL).reachable
            return (overseas, domestic)
        }.value

        // Same rule as the switch / recovery chain: a restart that was already
        // in flight when the user disabled the watchdog must not flip the phase
        // back to 正常 or send a message.
        guard self.config.enabled else {
            NetWatchLog.note("vpn restart result discarded: watchdog disabled")
            return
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
            case .moved:
                prefix = "已先切换到备用 Wi-Fi「\(config.backupSSID)」，"
            case .failed:
                prefix = "未能切换到备用 Wi-Fi「\(config.backupSSID)」，"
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
    }

    private func notify(config: NetWatchConfig, message: NetWatchMessage) async {
        guard config.webhookEnabled, !config.webhookURL.isEmpty else { return }
        await NetWatchWebhook.deliver(urlString: config.webhookURL, message: message)
    }

    /// How the backup-network pre-check ended (see `ensureOnBackupNetwork`).
    private enum BackupNetworkOutcome {
        /// No backup configured, or the machine is not on Wi-Fi at all.
        case skipped
        /// Already associated with the backup Wi-Fi.
        case alreadyOn
        /// Joined the backup Wi-Fi on this attempt.
        case moved
        /// A different Wi-Fi was associated but the join failed; the VPN
        /// restart still runs on the current network (old behaviour).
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
        guard !config.backupSSID.isEmpty else { return .skipped }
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
        if current == config.backupSSID {
            NetWatchLog.note("vpn pre-check: already on backup ssid=\(current)")
            return .alreadyOn
        }

        isSwitching = true
        defer { isSwitching = false }
        phase = .switching
        publishStatus()
        NetWatchLog.note("vpn pre-check: on \(current), joining backup ssid=\(config.backupSSID)")

        let password = KeychainStore.loadWiFiPassword(ssid: config.backupSSID) ?? ""
        let joined = await Task.detached {
            NetWatchProbe.joinWiFi(interface: interface,
                                   ssid: config.backupSSID,
                                   password: password,
                                   keepPoweredOn: true)
        }.value

        guard joined else {
            lastError = "无法连接备用 Wi-Fi \(config.backupSSID)"
            NetWatchLog.note("vpn pre-check: join backup failed (still on \(current))")
            return .failed
        }
        lastSwitch = Date()
        lastError = nil
        NetWatchLog.note("vpn pre-check: switched \(current) → \(config.backupSSID)")
        // Switching to the backup as part of the VPN pre-check also starts the
        // guard-Wi-Fi return timer.
        armGuardPollIfNeeded(config: self.config)
        return .moved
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

    /// Called at the end of each probe tick. Only acts on a healthy tick so it
    /// can never overlap the outage / VPN recovery path.
    private func maybeStartGuardAttempt() {
        guard config.enabled, config.hasGuardWiFi else { return }
        guard phase == .healthy, !needsRecovery else { return }
        // Upgrade / fresh-start case: the watchdog was enabled while already
        // connected to the backup Wi-Fi, so no switch event armed the timer.
        // The just-finished healthy probe knows the primary network — start
        // the wait now instead of leaving the poll dormant forever.
        if guardNextCheckAt == nil,
           NetWatchNetworkLabel.cached == "Wi-Fi「\(config.backupSSID)」" {
            armGuardPollIfNeeded(config: config)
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
        let primary = snapshot.primary
        let currentSSID = snapshot.ssid
        let sourceDescription = snapshot.label
        let usingWiFi = primary == interface
        NetWatchLog.note("guard attempt: manual=\(manual) primary=\(primary ?? "nil") usingWiFi=\(usingWiFi) source=\(sourceDescription) ssid=\(currentSSID ?? "nil") guard=\(guardSSID)")

        if !usingWiFi {
            // Active connection is wired (or none). Only proceed when wired is
            // genuinely usable for both domestic and overseas access.
            guard let wired = primary else {
                NetWatchLog.note("guard attempt: no active wired/wifi interface, skip")
                scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
                return
            }
            let wiredResult = await Task.detached {
                NetWatchProbe.testInterface(interface: wired,
                                            overseasURL: cfg.overseasProbeURL,
                                            domesticURL: cfg.domesticProbeURL,
                                            bindOverseas: false)
            }.value
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return }
            NetWatchLog.note("guard attempt: wired check ok=\(wiredResult.ok) (\(wiredResult.detail))")
            guard wiredResult.ok else {
                // Wired is the active route but unusable; switching Wi-Fi alone
                // would not move the default route, so wait for the next check.
                NetWatchLog.note("guard attempt: wired in use but not reachable, next check later")
                scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
                return
            }
        } else {
            guard let ssid = currentSSID else {
                NetWatchLog.note("guard attempt: Wi-Fi SSID unreadable (not associated or missing location permission), skip")
                scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
                return
            }
            if ssid == guardSSID || ssid == cfg.backupSSID {
                // Either already on the guard network or on the backup one:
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
            NetWatchLog.note("guard attempt failed: \(detail) → restoring backup Wi-Fi + OpenVPN")
            let restore = await restoreBackupAndVPN(config: cfg,
                                                    interface: interface,
                                                    attemptID: attemptID)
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
                phase = .failed(reason: "切回坚守 Wi-Fi 失败，且恢复备用网络未成功")
                lastError = "切回坚守 Wi-Fi 失败；恢复备用网络失败：\(restore.detail)"
                NetWatchLog.note("guard restore failed: \(restore.detail)")
            }
            scheduleNextGuardCheck(guardSSID: guardSSID, attemptID: attemptID)
            let nextLabel = guardNextCheckAt.map { Self.stampFormatter.string(from: $0) } ?? "未安排"
            let networkLabel = await refreshNetworkLabel()
            guard isGuardAttemptValid(guardSSID: guardSSID, attemptID: attemptID) else { return }
            publishStatus()
            if cfg.notifyOnFailure {
                let vpnAuto = cfg.vpnTestEnabled && !cfg.vpnAppPath.isEmpty
                let restoreText = restore.ok
                    ? (vpnAuto
                        ? "已切回备用 Wi-Fi「\(cfg.backupSSID)」并重新打开 OpenVPN（\(restore.detail)）"
                        : "已切回备用 Wi-Fi「\(cfg.backupSSID)」（\(restore.detail)）")
                    : "恢复备用网络未完全成功：\(restore.detail)"
                await notify(config: cfg, message: NetWatchMessage(
                    kind: .guardFailed,
                    reason: "\(manual ? "手动" : "定时")尝试切回坚守 Wi-Fi「\(guardSSID)」失败（原网络：\(sourceDescription)）",
                    result: "\(detail)；\(restoreText)；下次检查 \(nextLabel)",
                    detail: "当前网络：\(networkLabel)；\(restore.detail)"))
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

    /// Restores the pre-attempt state after a failed guard return: join the
    /// backup Wi-Fi again and relaunch OpenVPN (and wait for the overseas link).
    private func restoreBackupAndVPN(config cfg: NetWatchConfig,
                                     interface: String,
                                     attemptID: Int) async -> GuardRestoreResult {
        let backupSSID = cfg.backupSSID
        guard !backupSSID.isEmpty else {
            return GuardRestoreResult(ok: false, detail: "未配置备用 Wi-Fi")
        }
        let password = KeychainStore.loadWiFiPassword(ssid: backupSSID) ?? ""
        let joined = await Task.detached {
            NetWatchProbe.joinWiFi(interface: interface,
                                   ssid: backupSSID,
                                   password: password,
                                   keepPoweredOn: true)
        }.value
        guard isGuardAttemptValid(guardSSID: cfg.guardSSID, attemptID: attemptID) else {
            return GuardRestoreResult(ok: false, detail: "守护已关闭或配置已变化")
        }
        if joined {
            lastSwitch = Date()
            NetWatchLog.note("guard restore: joined backup ssid=\(backupSSID)")
        } else {
            // Never start OpenVPN while the machine may still be on the guard
            // Wi-Fi (guard and OpenVPN are mutually exclusive). The next
            // scheduled attempt will retry both steps.
            NetWatchLog.note("guard restore: join backup failed ssid=\(backupSSID), VPN not relaunched")
            return GuardRestoreResult(ok: false,
                                      detail: "无法切回备用 Wi-Fi「\(backupSSID)」，未重新打开 OpenVPN")
        }
        var vpnOK = true
        var vpnDetail = "已关闭 VPN 自动处理"
        if cfg.vpnTestEnabled && !cfg.vpnAppPath.isEmpty {
            let ok = await Task.detached {
                NetWatchProbe.launchVPN(appPath: cfg.vpnAppPath,
                                        verifyURL: cfg.overseasProbeURL,
                                        waitSeconds: cfg.vpnWaitSeconds)
            }.value
            vpnOK = ok
            vpnDetail = ok ? "OpenVPN 已重新打开" : "OpenVPN 重新打开失败"
            NetWatchLog.note("guard restore: relaunch vpn ok=\(ok)")
        }
        let ok = joined && vpnOK
        let detail = "备用 Wi-Fi「\(backupSSID)」\(joined ? "已连接" : "连接失败")；\(vpnDetail)"
        return GuardRestoreResult(ok: ok, detail: detail)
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
