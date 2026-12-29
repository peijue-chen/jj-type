//
//  SettingsBackup.swift
//  jj-type
//
//  Export / import every user-facing setting as a versioned JSON file.
//  API keys and guarded Wi-Fi passwords are exported too (the user explicitly
//  asked for a complete backup) — they are written in PLAINTEXT inside the
//  backup file, and the settings UI says so before exporting. The file stays
//  local (NSSavePanel), never uploaded anywhere.
//
//  Scope: whitelisted `jjtype.*` UserDefaults keys, deliberately excluding
//  window frames, permission-guided markers, histories and translation cache
//  (machine-local / ephemeral, not configuration).
//

import Foundation

extension Notification.Name {
    /// Posted after a backup has been applied to UserDefaults / Keychain.
    static let jjTypeSettingsImported = Notification.Name("jjTypeSettingsImported")
}

enum SettingsBackupError: LocalizedError {
    case unsupportedFormat
    case unsupportedVersion(Int)
    case malformed(String)
    case empty

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            return "这不是 JJType 的配置备份文件"
        case .unsupportedVersion(let version):
            return "备份文件版本（\(version)）比当前应用更新，无法导入"
        case .malformed(let detail):
            return "备份文件内容损坏：\(detail)"
        case .empty:
            return "备份文件中没有任何可导入的设置"
        }
    }
}

/// Tagged JSON value that round-trips every UserDefaults type without losing
/// Bool-vs-Int (NSNumber is ambiguous in plain JSON).
struct BackupValue: Codable, Equatable {
    enum Kind: String, Codable {
        case string, int, double, bool, data, date, array, dictionary
    }

    let kind: Kind
    var string: String?
    var int: Int?
    var double: Double?
    var bool: Bool?
    var data: String?
    var date: Double?
    var array: [BackupValue]?
    var dictionary: [String: BackupValue]?

    static func encode(_ value: Any) -> BackupValue? {
        if let string = value as? String {
            return BackupValue(kind: .string, string: string)
        }
        if let date = value as? Date {
            return BackupValue(kind: .date, date: date.timeIntervalSince1970)
        }
        if let data = value as? Data {
            return BackupValue(kind: .data, data: data.base64EncodedString())
        }
        if let array = value as? [Any] {
            let items = array.compactMap { encode($0) }
            return BackupValue(kind: .array, array: items)
        }
        if let dictionary = value as? [String: Any] {
            var mapped: [String: BackupValue] = [:]
            for (key, item) in dictionary {
                if let encoded = encode(item) { mapped[key] = encoded }
            }
            return BackupValue(kind: .dictionary, dictionary: mapped)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return BackupValue(kind: .bool, bool: number.boolValue)
            }
            let objCType = String(cString: number.objCType)
            if objCType == "d" || objCType == "f" {
                return BackupValue(kind: .double, double: number.doubleValue)
            }
            return BackupValue(kind: .int, int: number.intValue)
        }
        return nil
    }

    func decode() -> Any? {
        switch kind {
        case .string: return string
        case .int: return int
        case .double: return double
        case .bool: return bool
        case .data: return data.flatMap { Data(base64Encoded: $0) }
        case .date: return date.map { Date(timeIntervalSince1970: $0) }
        case .array: return array?.compactMap { $0.decode() }
        case .dictionary:
            guard let dictionary else { return nil }
            var mapped: [String: Any] = [:]
            for (key, item) in dictionary {
                if let decoded = item.decode() { mapped[key] = decoded }
            }
            return mapped
        }
    }
}

struct SettingsBackup: Codable {
    static let formatId = "jjtype.settings-backup"
    static let currentVersion = 1

    var format: String
    var version: Int
    var appVersion: String
    var exportedAt: Date
    var defaults: [String: BackupValue]
    /// Provider UUID string → API key (plaintext, see file header).
    var apiKeys: [String: String]?
    /// NetWatch Wi-Fi SSID → password (plaintext).
    var wifiPasswords: [String: String]?
    /// NetWatch SSID → 网页认证 password (plaintext, same file rules).
    var portalPasswords: [String: String]?
}

enum SettingsBackupService {
    /// Keys that are configuration and therefore travel with a backup.
    /// Everything matching `jjtype.` is included unless explicitly excluded.
    private static let excludedExact: Set<String> = [
        "jjtype.devToolWindow",
        "jjtype.devToolWindowFrame",
        "jjtype.cleanerWindowFrame",
        "jjtype.downloadWindow.v2",
        "jjtype.qrWindow",
        "jjtype.qrWindowFrame",
        "jjtype.translationWindow",
        "jjtype.translationWindowFrame",
        "jjtype.lastTranslation.input",
        "jjtype.lastTranslation.result",
        "jjtype.colorPicker.history",
        "jjtype.guided.accessibility",
        "jjtype.update.lastCheck",
        "jjtype.actionHandler",
        "jjtype.locationAuthorizationChanged",
        "jjtype.netWatch.statusChanged",
    ]

    private static let excludedPrefixes: [String] = [
        "jjtype.lastTranslation.",
        "jjtype.launcher.usage",
    ]

    static func isAllowedKey(_ key: String) -> Bool {
        guard key.hasPrefix("jjtype.") else { return false }
        if excludedExact.contains(key) { return false }
        if excludedPrefixes.contains(where: { key.hasPrefix($0) }) { return false }
        if key.contains("WindowFrame") || key.hasSuffix("Window") && key != "jjtype.qrWindow" {
            return false
        }
        return true
    }

    // MARK: - Export

    static func makeBackup(defaults: UserDefaults = .standard) -> SettingsBackup {
        let all = defaults.dictionaryRepresentation()
        var exported: [String: BackupValue] = [:]
        for (key, value) in all where isAllowedKey(key) {
            if let encoded = BackupValue.encode(value) {
                exported[key] = encoded
            }
        }
        var apiKeys: [String: String] = [:]
        if let data = defaults.data(forKey: SettingsStore.Key.providers),
           let providers = try? JSONDecoder().decode([ProviderConfig].self, from: data) {
            for provider in providers {
                if let key = KeychainStore.loadAPIKey(for: provider.id), !key.isEmpty {
                    apiKeys[provider.id.uuidString] = key
                }
            }
        }
        var wifiPasswords: [String: String] = [:]
        var portalPasswords: [String: String] = [:]
        if let data = defaults.data(forKey: SettingsStore.Key.netWatchConfig),
           let net = try? JSONDecoder().decode(NetWatchConfig.self, from: data) {
            // Every configured network: backup lists hold several entries now.
            let ssids = net.backupNetworks.map(\.ssid) + [net.guardSSID]
            for ssid in ssids where !ssid.isEmpty {
                if let password = KeychainStore.loadWiFiPassword(ssid: ssid), !password.isEmpty {
                    wifiPasswords[ssid] = password
                }
                if let password = KeychainStore.loadPortalPassword(ssid: ssid), !password.isEmpty {
                    portalPasswords[ssid] = password
                }
            }
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "unknown"
        return SettingsBackup(format: SettingsBackup.formatId,
                              version: SettingsBackup.currentVersion,
                              appVersion: version,
                              exportedAt: Date(),
                              defaults: exported,
                              apiKeys: apiKeys.isEmpty ? nil : apiKeys,
                              wifiPasswords: wifiPasswords.isEmpty ? nil : wifiPasswords,
                              portalPasswords: portalPasswords.isEmpty ? nil : portalPasswords)
    }

    static func encode(_ backup: SettingsBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(backup)
    }

    static func decode(_ data: Data) throws -> SettingsBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup: SettingsBackup
        do {
            backup = try decoder.decode(SettingsBackup.self, from: data)
        } catch {
            throw SettingsBackupError.malformed(error.localizedDescription)
        }
        guard backup.format == SettingsBackup.formatId else {
            throw SettingsBackupError.unsupportedFormat
        }
        guard backup.version <= SettingsBackup.currentVersion else {
            throw SettingsBackupError.unsupportedVersion(backup.version)
        }
        guard !backup.defaults.isEmpty else { throw SettingsBackupError.empty }
        return backup
    }

    /// Applies a decoded backup: replaces whitelisted defaults, replaces API
    /// keys for the backed-up providers and Wi-Fi passwords for the backed-up
    /// SSIDs. Callers must broadcast `.jjTypeSettingsImported` afterwards.
    static func apply(_ backup: SettingsBackup, defaults: UserDefaults = .standard) {
        // Collect the existing provider ids / SSIDs before overwriting so
        // stale secrets don't survive an import that removed them.
        var oldProviderIDs: [UUID] = []
        if let data = defaults.data(forKey: SettingsStore.Key.providers),
           let providers = try? JSONDecoder().decode([ProviderConfig].self, from: data) {
            oldProviderIDs = providers.map(\.id)
        }
        var oldSSIDs: [String] = []
        if let data = defaults.data(forKey: SettingsStore.Key.netWatchConfig),
           let net = try? JSONDecoder().decode(NetWatchConfig.self, from: data) {
            oldSSIDs = (net.backupNetworks.map(\.ssid) + [net.guardSSID]).filter { !$0.isEmpty }
        }

        // Overwrite only keys present in this backup. Removing every current
        // whitelisted key first meant an older-version backup wiped settings
        // introduced by newer versions.
        for (key, value) in backup.defaults where isAllowedKey(key) {
            if let plist = value.decode() {
                defaults.set(plist, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }

        // `nil` means the backup carries no key payload (an old backup or an
        // export where the Keychain read failed). Leave this machine's keys
        // alone instead of deleting them because the export was incomplete.
        if let keys = backup.apiKeys {
            for id in oldProviderIDs {
                KeychainStore.deleteAPIKey(for: id)
            }
            for (idString, key) in keys {
                guard let id = UUID(uuidString: idString), !key.isEmpty else { continue }
                try? KeychainStore.saveAPIKey(key, for: id)
            }
        }
        if let passwords = backup.wifiPasswords {
            for ssid in oldSSIDs {
                KeychainStore.deleteWiFiPassword(ssid: ssid)
            }
            for (ssid, password) in passwords where !ssid.isEmpty {
                KeychainStore.saveWiFiPassword(password, ssid: ssid)
            }
        }
        if let passwords = backup.portalPasswords {
            for ssid in oldSSIDs {
                KeychainStore.deletePortalPassword(ssid: ssid)
            }
            for (ssid, password) in passwords where !ssid.isEmpty {
                KeychainStore.savePortalPassword(password, ssid: ssid)
            }
        }
    }
}
