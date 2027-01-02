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
    /// API-client 认证配置 secrets (plaintext, same file rules). The profile METADATA
    /// travels with `jjtype.apiClient.authProfiles` in `defaults`, so without this the
    /// imported machine got a list of profiles with empty credentials — every request
    /// answered 401 and nothing said why. Key = profile UUID string; a custom-header
    /// profile stores one entry per row as "<profileUuid>|<headerUuid>".
    var authSecrets: [String: String]?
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
        "jjtype.apiClient.openTabs",
        "jjtype.apiClient.lastRequest",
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
        let authSecrets = collectAuthSecrets()
        return SettingsBackup(format: SettingsBackup.formatId,
                              version: SettingsBackup.currentVersion,
                              appVersion: version,
                              exportedAt: Date(),
                              defaults: exported,
                              apiKeys: apiKeys.isEmpty ? nil : apiKeys,
                              wifiPasswords: wifiPasswords.isEmpty ? nil : wifiPasswords,
                              portalPasswords: portalPasswords.isEmpty ? nil : portalPasswords,
                              authSecrets: authSecrets.isEmpty ? nil : authSecrets)
    }

    /// Every API-client credential currently in the Keychain, keyed as `apply` reads
    /// it back (see `SettingsBackup.authSecrets`).
    static func collectAuthSecrets(defaults: UserDefaults = .standard) -> [String: String] {
        let store = APIAuthStore(defaults: defaults)
        var secrets: [String: String] = [:]
        for meta in store.profiles {
            guard let profile = store.fullProfile(id: meta.id) else { continue }
            let prefix = meta.id.uuidString
            switch meta.type {
            case .none:
                break
            case .bearer:
                if !profile.bearerToken.isEmpty { secrets[prefix] = profile.bearerToken }
            case .basic:
                if !profile.basicPassword.isEmpty { secrets[prefix] = profile.basicPassword }
            case .apiKey:
                if !profile.apiKeyValue.isEmpty { secrets[prefix] = profile.apiKeyValue }
            case .customHeaders:
                for header in meta.customHeaders {
                    let value = profile.customValues[header.id] ?? ""
                    if !value.isEmpty { secrets["\(prefix)|\(header.id)"] = value }
                }
            }
        }
        return secrets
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
        if let secrets = backup.authSecrets {
            restoreAuthSecrets(secrets, defaults: defaults)
        }
    }

    /// Writes the backup's API-client credentials onto the profiles that exist AFTER
    /// the defaults import, because the profile list itself travels in `defaults`.
    /// `APIAuthStore.save(_:)` prunes custom-header rows the imported profile no longer
    /// has, so a local credential cannot outlive the profile it belongs to.
    private static func restoreAuthSecrets(_ secrets: [String: String], defaults: UserDefaults) {
        let store = APIAuthStore(defaults: defaults)
        for meta in store.profiles {
            guard var profile = store.fullProfile(id: meta.id) else { continue }
            let prefix = meta.id.uuidString
            switch meta.type {
            case .none:
                break
            case .bearer:
                profile.bearerToken = secrets[prefix] ?? ""
            case .basic:
                profile.basicPassword = secrets[prefix] ?? ""
            case .apiKey:
                profile.apiKeyValue = secrets[prefix] ?? ""
            case .customHeaders:
                for header in meta.customHeaders {
                    profile.customValues[header.id] = secrets["\(prefix)|\(header.id)"] ?? ""
                }
            }
            store.save(profile)
        }
    }
}

// MARK: - Import preview

/// One compared setting, for the import preview table. Pure data so the
/// comparison is unit-testable without a window.
struct SettingsBackupDiffRow: Equatable {
    enum Change: String {
        case changed = "修改"
        case added = "新增"
        case same = "相同"

        var symbol: String {
            switch self {
            case .changed: return "arrow.left.arrow.right"
            case .added: return "plus.circle"
            case .same: return "checkmark.circle"
            }
        }
    }

    let key: String
    let change: Change
    let current: String
    let incoming: String
}

struct SettingsBackupDiff {
    /// Changed first, then added, then unchanged — the rows worth reading are on top.
    let rows: [SettingsBackupDiffRow]
    let changedCount: Int
    let addedCount: Int
    let sameCount: Int
    /// Current settings the backup does not mention (they are left alone).
    let untouchedCount: Int
    let apiKeyCount: Int
    /// Provider ids this machine has but the backup does not: applying removes
    /// their Keychain entries, so the preview must say so.
    let lostApiKeyCount: Int
    let wifiPasswordCount: Int
    let portalPasswordCount: Int
    /// API-client 认证配置 secrets carried by the backup (0 on an older file).
    let authSecretCount: Int

    var headline: String {
        var parts: [String] = []
        if changedCount > 0 { parts.append("\(changedCount) 项修改") }
        if addedCount > 0 { parts.append("\(addedCount) 项新增") }
        if sameCount > 0 { parts.append("\(sameCount) 项相同") }
        return parts.isEmpty ? "没有差异" : parts.joined(separator: " · ")
    }

    /// Compares a decoded backup against what is set right now.
    static func compare(_ backup: SettingsBackup, defaults: UserDefaults = .standard) -> SettingsBackupDiff {
        let live = defaults.dictionaryRepresentation()
        var rows: [SettingsBackupDiffRow] = []
        var changed = 0
        var added = 0
        var same = 0
        for key in backup.defaults.keys.sorted() where SettingsBackupService.isAllowedKey(key) {
            let incoming = backup.defaults[key]
            let current = live[key].flatMap { BackupValue.encode($0) }
            let change: SettingsBackupDiffRow.Change
            if current == nil {
                change = .added
                added += 1
            } else if current == incoming {
                change = .same
                same += 1
            } else {
                change = .changed
                changed += 1
            }
            rows.append(SettingsBackupDiffRow(key: key, change: change,
                                              current: describe(current),
                                              incoming: describe(incoming)))
        }
        rows.sort { lhs, rhs in
            if lhs.change != rhs.change { return lhs.change.sortRank < rhs.change.sortRank }
            return lhs.key < rhs.key
        }

        var untouched = 0
        for key in live.keys where SettingsBackupService.isAllowedKey(key) && backup.defaults[key] == nil {
            untouched += 1
        }

        var currentProviderIDs = Set<String>()
        if let data = defaults.data(forKey: SettingsStore.Key.providers),
           let providers = try? JSONDecoder().decode([ProviderConfig].self, from: data) {
            currentProviderIDs = Set(providers.map { $0.id.uuidString })
        }
        let backupKeyIDs = Set((backup.apiKeys?.keys.map { $0 }) ?? [])
        let lostKeys = currentProviderIDs.subtracting(backupKeyIDs).count

        return SettingsBackupDiff(rows: rows, changedCount: changed, addedCount: added,
                                  sameCount: same, untouchedCount: untouched,
                                  apiKeyCount: backup.apiKeys?.count ?? 0,
                                  lostApiKeyCount: backup.apiKeys == nil ? 0 : lostKeys,
                                  wifiPasswordCount: backup.wifiPasswords?.count ?? 0,
                                  portalPasswordCount: backup.portalPasswords?.count ?? 0,
                                  authSecretCount: backup.authSecrets?.count ?? 0)
    }

    /// Short human rendering of one value — the preview never shows a secret or a
    /// 200 KB JSON blob, only enough to recognise what changes.
    static func describe(_ value: BackupValue?) -> String {
        guard let value else { return "未设置" }
        switch value.kind {
        case .bool: return value.bool == true ? "开" : "关"
        case .int: return "\(value.int ?? 0)"
        case .double: return "\(value.double ?? 0)"
        case .date:
            guard let stamp = value.date else { return "未设置" }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return formatter.string(from: Date(timeIntervalSince1970: stamp))
        case .data:
            guard let raw = value.data, let data = Data(base64Encoded: raw) else { return "二进制" }
            if let text = String(data: data, encoding: .utf8) {
                return describe(BackupValue(kind: .string, string: text))
            }
            return "\(data.count / 1024) KB"
        case .string:
            let text = value.string ?? ""
            // A JSON blob stored as a string (hotkeys, action lists) reads better
            // parsed than clipped.
            if let data = text.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) {
                return describeJSON(object)
            }
            return clip(text)
        case .array, .dictionary:
            guard let decoded = value.decode() else { return "空" }
            return describeJSON(decoded)
        }
    }

    private static func describeJSON(_ object: Any) -> String {
        if let array = object as? [Any] {
            let names = array.compactMap { item -> String? in
                guard let dict = item as? [String: Any] else { return nil }
                for field in ["name", "title", "ssid", "label"] {
                    if let value = dict[field] as? String, !value.isEmpty { return value }
                }
                return nil
            }
            if names.isEmpty { return "\(array.count) 项" }
            return "\(array.count) 项：" + clip(names.prefix(4).joined(separator: "、"), limit: 60)
        }
        if let dict = object as? [String: Any] {
            if dict.isEmpty { return "空" }
            return "\(dict.count) 组：" + clip(dict.keys.sorted().prefix(6).joined(separator: " "), limit: 60)
        }
        if let number = object as? NSNumber { return "\(number)" }
        return clip("\(object)")
    }

    private static func clip(_ text: String, limit: Int = 80) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: " ")
        guard oneLine.count > limit else { return oneLine }
        return String(oneLine.prefix(limit)) + "…"
    }
}

private extension SettingsBackupDiffRow.Change {
    var sortRank: Int {
        switch self {
        case .changed: return 0
        case .added: return 1
        case .same: return 2
        }
    }
}
