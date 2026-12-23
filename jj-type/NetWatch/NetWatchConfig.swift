//
//  NetWatchConfig.swift
//  jj-type
//
//  Configuration for the network watchdog: backup Wi-Fi, VPN check, app
//  relaunch and webhook notification. Persisted in UserDefaults as JSON;
//  the Wi-Fi password lives in the Keychain (see KeychainStore).
//

import Foundation

struct NetWatchConfig: Equatable {
    var enabled: Bool = false

    // MARK: - Backup Wi-Fi

    var backupSSID: String = ""
    /// Empty means "auto-detect the Wi-Fi interface" (usually en0).
    var wifiInterface: String = ""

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
    /// backup network to return from, and must differ from it).
    var hasGuardWiFi: Bool {
        guardEnabled && !backupSSID.isEmpty && !guardSSID.isEmpty && guardSSID != backupSSID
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
        copy.backupSSID = copy.backupSSID.trimmingCharacters(in: .whitespacesAndNewlines)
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
        enabled && !backupSSID.isEmpty
    }
}

// MARK: - Codable

extension NetWatchConfig: Codable {
    private enum CodingKeys: String, CodingKey {
        case enabled
        case backupSSID
        case wifiInterface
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

    /// Decode with per-field fallbacks so a config written by an older build
    /// (missing newer keys) never fails to load.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = NetWatchConfig.default
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        backupSSID = try container.decodeIfPresent(String.self, forKey: .backupSSID) ?? fallback.backupSSID
        wifiInterface = try container.decodeIfPresent(String.self, forKey: .wifiInterface) ?? fallback.wifiInterface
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
