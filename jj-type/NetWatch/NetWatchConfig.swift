//
//  NetWatchConfig.swift
//  jj-type
//
//  Configuration for the network watchdog: backup Wi-Fi, VPN check, app
//  relaunch and webhook notification. Persisted in UserDefaults as JSON;
//  the Wi-Fi password lives in the Keychain (see KeychainStore).
//

import Foundation

/// One backup Wi-Fi network, together with the web-authentication credentials
/// that network needs (if any).
///
/// Credentials are never stored here: the Wi-Fi password lives under the SSID
/// and the portal password under `portal:<SSID>` in the Keychain, so a network
/// can only be signed in to from the machine that saved it.
struct BackupNetwork: Equatable {
    var ssid: String = ""

    /// Address of the login page this network puts in front of the internet, e.g.
    /// `http://192.168.1.1`. Joining such a Wi-Fi succeeds and still leaves every
    /// request landing on the portal, so the network is only usable once the
    /// credentials are posted too. Empty = no web authentication.
    ///
    /// A full login endpoint is accepted as well (see `NetWatchProbe.portalEndpoint`).
    var portalURL: String = ""
    /// The account typed into the portal's 账号 field.
    var portalUser: String = ""

    /// True when this network has a portal the watchdog could sign in to.
    var hasPortalLogin: Bool {
        !portalURL.isEmpty && !portalUser.isEmpty
    }

    /// Trims every text field — a name copied from a router page routinely
    /// carries a trailing space, and SSID matching is exact.
    func normalized() -> BackupNetwork {
        var copy = self
        copy.ssid = copy.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.portalURL = copy.portalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.portalUser = copy.portalUser.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }
}

extension BackupNetwork: Codable {
    /// Hand-written defaults: the synthesized decoder treats every key as
    /// REQUIRED, so one entry without the optional portal fields would fail the
    /// whole config decode and silently reset all watchdog settings.
    private enum CodingKeys: String, CodingKey {
        case ssid
        case portalURL
        case portalUser
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ssid = try container.decodeIfPresent(String.self, forKey: .ssid) ?? ""
        portalURL = try container.decodeIfPresent(String.self, forKey: .portalURL) ?? ""
        portalUser = try container.decodeIfPresent(String.self, forKey: .portalUser) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ssid, forKey: .ssid)
        try container.encode(portalURL, forKey: .portalURL)
        try container.encode(portalUser, forKey: .portalUser)
    }
}

struct NetWatchConfig: Equatable {
    var enabled: Bool = false

    // MARK: - Backup Wi-Fi

    /// Networks to fall back to, MOST PREFERRED FIRST. On an outage the
    /// watchdog joins them in this order and moves to the next one only when
    /// the previous cannot be joined or cannot actually carry traffic — so a
    /// portal that rejects the credentials, a powered-off radio or a dead AP
    /// costs one network, not the whole fallback chain.
    ///
    /// The FIRST entry is also the network the guard-Wi-Fi return path restores
    /// to when moving back to the guard network fails.
    var backupNetworks: [BackupNetwork] = []

    /// SSID of the preferred backup network (empty = none configured).
    var primaryBackupSSID: String {
        backupNetworks.first?.ssid ?? ""
    }
    /// True when the machine should treat `ssid` as one of its own backup
    /// networks (used by the guard poll, which must not "return" from a network
    /// the watchdog deliberately switched to).
    func isBackupSSID(_ ssid: String) -> Bool {
        !ssid.isEmpty && backupNetworks.contains { $0.ssid == ssid }
    }

    /// Network entry carrying the portal credentials for `ssid`, if configured.
    func backupNetwork(for ssid: String) -> BackupNetwork? {
        guard !ssid.isEmpty else { return nil }
        return backupNetworks.first { $0.ssid == ssid }
    }

    /// True when any configured network needs a web login.
    var hasAnyPortal: Bool {
        backupNetworks.contains { $0.hasPortalLogin }
    }

    // MARK: - Wi-Fi interface

    /// Empty means "auto-detect the Wi-Fi interface" (usually en0).
    var wifiInterface: String = ""

    // MARK: - Wired suspend

    /// When true, a failover that starts while the default route sits on a
    /// broken wired link first disables that wired service so the backup Wi-Fi
    /// can take over the default route, and re-enables it (with a bound
    /// domestic + overseas check, R16) before returning to the guard Wi-Fi.
    /// Disable to fall back to the previous behaviour (join Wi-Fi only).
    var wiredSuspendEnabled: Bool = true

    // MARK: - Guard Wi-Fi (坚守 Wi-Fi)

    /// Master switch for the guard-Wi-Fi return poll. The SSID / password can
    /// stay saved while this is off; unchecked cancels pending polling and
    /// makes the feature inert. Defaults to true so existing configs without
    /// this key keep the previous behavior.
    var guardEnabled: Bool = true
    /// Network to return to after spending time on the backup Wi-Fi.
    ///
    /// The guard network is used WITHOUT OpenVPN: whenever the watchdog moves
    /// back to it, OpenVPN is quit first. The password lives in the same
    /// Keychain service (`com.aigens.jj-type.netwatch`), keyed by SSID.
    var guardSSID: String = ""
    /// Wait this long after switching to the backup before the first attempt.
    var guardCheckDelaySeconds: Int = 1_800
    /// Retry interval after a failed attempt, until the guard network works.
    var guardCheckIntervalSeconds: Int = 3_600

    /// True when a usable guard Wi-Fi is configured and switched on (needs a
    /// backup network to return from, and must not be one of them).
    var hasGuardWiFi: Bool {
        guardEnabled && !backupNetworks.isEmpty && !guardSSID.isEmpty
            && !isBackupSSID(guardSSID)
    }

    // MARK: - Detection

    /// Overseas URL. Reaching it is the real proof that the "road abroad" works
    /// — regardless of HOW that road is provided (OpenVPN, another client, or
    /// a network that is itself a VPN). 2xx/3xx counts as reachable (see
    /// `NetWatchProbe.isReachable`); a 4xx/5xx or no answer does not.
    var overseasProbeURL: String = "https://www.google.com.hk/"
    /// Domestic URL. Used to tell "the whole internet is down" apart from
    /// "只有出国的路断了" — a distinction the old VPN-status-only check missed.
    ///
    /// `https://ip.cn/` is NOT the default any more: on a normal network it
    /// redirects to `http://127.0.0.1/` (measured 2026-12-01), which is a local
    /// proxy / hijack shaped answer. It stays in the fallback list.
    var domesticProbeURL: String = "https://www.baidu.com/"
    var checkIntervalSeconds: Int = 30
    var outageThresholdSeconds: Int = 600
    var switchCooldownSeconds: Int = 300

    // MARK: - VPN

    var vpnTestEnabled: Bool = true
    /// Only the App path matters: the watchdog decides with the overseas LINK
    /// whether the tunnel works, and "connect" is implemented as quit + relaunch
    /// of this app. A VPN service name is deliberately NOT asked for — a VPN may
    /// be provided by another client, or the network itself may be a VPN.
    var vpnAppPath: String = "/Applications/OpenVPN Connect/OpenVPN Connect.app"
    var vpnGraceSeconds: Int = 120
    var vpnWaitSeconds: Int = 60

    // MARK: - App to relaunch after recovery

    var launchAppEnabled: Bool = false
    var launchAppPath: String = ""

    // MARK: - Webhook

    var webhookEnabled: Bool = false
    var webhookURL: String = ""
    var notifyOnSuccess: Bool = true
    var notifyOnFailure: Bool = true
    /// Minimum degraded duration before a "网络已恢复" notice is sent for an
    /// incident that never reached the switch/VPN chain (the tunnel reconnecting
    /// on its own, or a captive portal being cleared).
    ///
    /// Without a floor the watchdog would post a message every time the VPN
    /// hiccuped: a real netwatch.log showed ten 15-30 s `localOnly` blips in a
    /// single hour. 60 s keeps those quiet while still reporting every outage a
    /// human would notice, the moment it ends.
    ///
    /// Incidents that DID reach the switch chain always report their recovery
    /// (they were already announced by a switch failure message). A real link
    /// outage (`noLink`) is also ALWAYS reported on recovery, regardless of this
    /// floor — it is a full network drop, not a tunnel blip.
    var recoveryNoticeMinSeconds: Int = 60

    // MARK: - Heartbeat

    /// Periodic "still running" webhook so the user knows the watchdog is alive.
    ///
    /// Deliberately NOT a dedicated timer: the heartbeat is evaluated on the
    /// normal probe tick and only fires once the interval has elapsed, so a
    /// 30 s check interval means the heartbeat lands within 30 s of the target.
    var heartbeatEnabled: Bool = true
    var heartbeatIntervalSeconds: Int = 7_200

    static let `default` = NetWatchConfig()

    /// Clamp values into sane ranges so a typo in the UI cannot spin the
    /// watchdog into a tight loop or disable the cooldown entirely.
    func sanitized() -> NetWatchConfig {
        var copy = self
        copy.checkIntervalSeconds = min(max(copy.checkIntervalSeconds, 10), 3_600)
        copy.outageThresholdSeconds = min(max(copy.outageThresholdSeconds, 30), 86_400)
        copy.switchCooldownSeconds = min(max(copy.switchCooldownSeconds, 60), 86_400)
        copy.vpnGraceSeconds = min(max(copy.vpnGraceSeconds, 30), 86_400)
        copy.vpnWaitSeconds = min(max(copy.vpnWaitSeconds, 10), 600)
        // 0 disables the floor (every recovery is reported, blips included).
        copy.recoveryNoticeMinSeconds = min(max(copy.recoveryNoticeMinSeconds, 0), 86_400)
        // 5 minutes .. 24 hours. A shorter heartbeat would just be noise.
        copy.heartbeatIntervalSeconds = min(max(copy.heartbeatIntervalSeconds, 300), 86_400)
        copy.backupNetworks = copy.backupNetworks
            .map { $0.normalized() }
            .filter { !$0.ssid.isEmpty }
        // Two entries for the same network would double the join attempts and make
        // the password/portal ownership rules ambiguous; keep the first mention,
        // which is also the one the fallback order already points at.
        var seenSSIDs = Set<String>()
        copy.backupNetworks = copy.backupNetworks.filter { seenSSIDs.insert($0.ssid).inserted }
        copy.guardSSID = copy.guardSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.guardCheckDelaySeconds = min(max(copy.guardCheckDelaySeconds, 60), 86_400)
        copy.guardCheckIntervalSeconds = min(max(copy.guardCheckIntervalSeconds, 300), 86_400)
        copy.wifiInterface = copy.wifiInterface.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.vpnAppPath = copy.vpnAppPath.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.launchAppPath = copy.launchAppPath.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.webhookURL = copy.webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.overseasProbeURL = copy.overseasProbeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.overseasProbeURL.isEmpty {
            copy.overseasProbeURL = NetWatchConfig.default.overseasProbeURL
        }
        copy.domesticProbeURL = copy.domesticProbeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.domesticProbeURL.isEmpty {
            copy.domesticProbeURL = NetWatchConfig.default.domesticProbeURL
        }
        return copy
    }

    /// True when the watchdog has enough information to do its job.
    var isRunnable: Bool {
        enabled && !backupNetworks.isEmpty
    }
}

// MARK: - Codable

extension NetWatchConfig: Codable {
    private enum CodingKeys: String, CodingKey {
        case enabled
        case backupNetworks
        case wifiInterface
        case wiredSuspendEnabled
        case guardEnabled
        case guardSSID
        case guardCheckDelaySeconds
        case guardCheckIntervalSeconds
        case overseasProbeURL
        case domesticProbeURL
        case checkIntervalSeconds
        case outageThresholdSeconds
        case switchCooldownSeconds
        case vpnTestEnabled
        case vpnAppPath
        case vpnGraceSeconds
        case vpnWaitSeconds
        case launchAppEnabled
        case launchAppPath
        case webhookEnabled
        case webhookURL
        case notifyOnSuccess
        case notifyOnFailure
        case recoveryNoticeMinSeconds
        case heartbeatEnabled
        case heartbeatIntervalSeconds
    }

    /// Keys written by builds that supported only ONE backup network.
    private enum LegacyBackupKeys: String, CodingKey {
        case backupSSID
        case portalURL
        case portalUser
    }

    /// Decode with per-field fallbacks so a config written by an older build
    /// (missing newer keys) never fails to load.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = NetWatchConfig.default
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        var networks = try container.decodeIfPresent([BackupNetwork].self, forKey: .backupNetworks) ?? []
        // A config from before backup networks existed carries one flat
        // SSID + portal pair; promote it so an upgrade keeps working.
        if networks.isEmpty,
           let legacy = try? decoder.container(keyedBy: LegacyBackupKeys.self),
           let ssid = (try? legacy.decodeIfPresent(String.self, forKey: .backupSSID)) ?? nil,
           !ssid.isEmpty {
            networks = [BackupNetwork(
                ssid: ssid,
                portalURL: (try? legacy.decodeIfPresent(String.self, forKey: .portalURL)) ?? nil ?? "",
                portalUser: (try? legacy.decodeIfPresent(String.self, forKey: .portalUser)) ?? nil ?? ""
            )]
        }
        backupNetworks = networks
        wifiInterface = try container.decodeIfPresent(String.self, forKey: .wifiInterface) ?? fallback.wifiInterface
        wiredSuspendEnabled = try container.decodeIfPresent(Bool.self, forKey: .wiredSuspendEnabled) ?? fallback.wiredSuspendEnabled
        guardEnabled = try container.decodeIfPresent(Bool.self, forKey: .guardEnabled) ?? fallback.guardEnabled
        guardSSID = try container.decodeIfPresent(String.self, forKey: .guardSSID) ?? fallback.guardSSID
        guardCheckDelaySeconds = try container.decodeIfPresent(Int.self, forKey: .guardCheckDelaySeconds) ?? fallback.guardCheckDelaySeconds
        guardCheckIntervalSeconds = try container.decodeIfPresent(Int.self, forKey: .guardCheckIntervalSeconds) ?? fallback.guardCheckIntervalSeconds
        overseasProbeURL = try container.decodeIfPresent(String.self, forKey: .overseasProbeURL) ?? fallback.overseasProbeURL
        domesticProbeURL = try container.decodeIfPresent(String.self, forKey: .domesticProbeURL) ?? fallback.domesticProbeURL
        checkIntervalSeconds = try container.decodeIfPresent(Int.self, forKey: .checkIntervalSeconds) ?? fallback.checkIntervalSeconds
        outageThresholdSeconds = try container.decodeIfPresent(Int.self, forKey: .outageThresholdSeconds) ?? fallback.outageThresholdSeconds
        switchCooldownSeconds = try container.decodeIfPresent(Int.self, forKey: .switchCooldownSeconds) ?? fallback.switchCooldownSeconds
        vpnTestEnabled = try container.decodeIfPresent(Bool.self, forKey: .vpnTestEnabled) ?? fallback.vpnTestEnabled
        vpnAppPath = try container.decodeIfPresent(String.self, forKey: .vpnAppPath) ?? fallback.vpnAppPath
        vpnGraceSeconds = try container.decodeIfPresent(Int.self, forKey: .vpnGraceSeconds) ?? fallback.vpnGraceSeconds
        vpnWaitSeconds = try container.decodeIfPresent(Int.self, forKey: .vpnWaitSeconds) ?? fallback.vpnWaitSeconds
        launchAppEnabled = try container.decodeIfPresent(Bool.self, forKey: .launchAppEnabled) ?? fallback.launchAppEnabled
        launchAppPath = try container.decodeIfPresent(String.self, forKey: .launchAppPath) ?? fallback.launchAppPath
        webhookEnabled = try container.decodeIfPresent(Bool.self, forKey: .webhookEnabled) ?? fallback.webhookEnabled
        webhookURL = try container.decodeIfPresent(String.self, forKey: .webhookURL) ?? fallback.webhookURL
        notifyOnSuccess = try container.decodeIfPresent(Bool.self, forKey: .notifyOnSuccess) ?? fallback.notifyOnSuccess
        notifyOnFailure = try container.decodeIfPresent(Bool.self, forKey: .notifyOnFailure) ?? fallback.notifyOnFailure
        recoveryNoticeMinSeconds = try container.decodeIfPresent(Int.self, forKey: .recoveryNoticeMinSeconds) ?? fallback.recoveryNoticeMinSeconds
        heartbeatEnabled = try container.decodeIfPresent(Bool.self, forKey: .heartbeatEnabled) ?? fallback.heartbeatEnabled
        heartbeatIntervalSeconds = try container.decodeIfPresent(Int.self, forKey: .heartbeatIntervalSeconds) ?? fallback.heartbeatIntervalSeconds
    }
}
