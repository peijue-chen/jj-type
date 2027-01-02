//
//  APIAuthStore.swift
//  jj-type
//
//  Persistence for authentication profiles (feature B-1). Metadata lives in
//  UserDefaults as JSON; every SECRET lives only in the macOS Keychain under a
//  distinct service (`com.aigens.jj-type.api.auth`) so API-client credentials
//  never mix with AI-provider keys (`com.aigens.jj-type.provider`) or NetWatch
//  Wi-Fi passwords. The Keychain calls mirror Core/KeychainStore.swift exactly:
//  generic-password class, update-then-add, `kSecAttrAccessibleAfterFirstUnlock`.
//
//  MainActor by default (project sets SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor).
//  Keychain reads are synchronous and fast, so callers use them on the main
//  actor at send / export time.
//

import Foundation
import Security

final class APIAuthStore {
    static let keychainService = "com.aigens.jj-type.api.auth"
    private static let profilesKey = "jjtype.apiClient.authProfiles"

    private let defaults: UserDefaults
    private var metadataNeedsArchive = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Metadata (UserDefaults)

    func loadMetadata() -> [APIAuthProfileMetadata] {
        guard let data = defaults.data(forKey: Self.profilesKey), !data.isEmpty else { return [] }
        if let all = try? JSONDecoder().decode([APIAuthProfileMetadata].self, from: data) { return all }
        // Preserve the original bytes before a later save rewrites the list with only
        // the decodable subset; otherwise one corrupt element silently destroys every
        // other profile and orphans their Keychain entries.
        metadataNeedsArchive = true
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        var kept: [APIAuthProfileMetadata] = []
        for element in array {
            guard let chunk = try? JSONSerialization.data(withJSONObject: element),
                  let meta = try? JSONDecoder().decode(APIAuthProfileMetadata.self, from: chunk) else {
                continue
            }
            kept.append(meta)
        }
        return kept
    }

    private func saveMetadata(_ profiles: [APIAuthProfileMetadata]) {
        if metadataNeedsArchive, let raw = defaults.data(forKey: Self.profilesKey), !raw.isEmpty {
            let stamp = Int(Date().timeIntervalSince1970)
            defaults.set(raw, forKey: "\(Self.profilesKey).corrupt-\(stamp)")
            metadataNeedsArchive = false
        }
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: Self.profilesKey)
    }

    var profiles: [APIAuthProfileMetadata] { loadMetadata() }

    func metadata(id: UUID) -> APIAuthProfileMetadata? {
        loadMetadata().first { $0.id == id }
    }

    func name(id: UUID) -> String? {
        metadata(id: id)?.name
    }

    // MARK: - Full profile (metadata + Keychain secrets)

    /// Assembles a profile with its secrets read back from the Keychain. Returns
    /// nil when the profile id is unknown.
    func fullProfile(id: UUID) -> APIAuthProfile? {
        guard let meta = metadata(id: id) else { return nil }
        var profile = APIAuthProfile(metadata: meta)
        switch meta.type {
        case .none:
            break
        case .bearer:
            profile.bearerToken = loadSecret(account: account(for: id)) ?? ""
        case .basic:
            profile.basicPassword = loadSecret(account: account(for: id)) ?? ""
        case .apiKey:
            profile.apiKeyValue = loadSecret(account: account(for: id)) ?? ""
        case .customHeaders:
            for header in meta.customHeaders {
                profile.customValues[header.id] = loadSecret(account: customAccount(profile: id, header: header.id)) ?? ""
            }
        }
        return profile
    }

    /// The injections a request should get from the attached profile, or [] when
    /// nothing is attached / the profile no longer exists.
    func injections(profileID: UUID?) -> [APIAuthInjection] {
        guard let profileID, let profile = fullProfile(id: profileID) else { return [] }
        return APIAuthResolver.injections(profile)
    }

    // MARK: - Save / delete

    /// Inserts or replaces a profile: writes metadata to UserDefaults and every
    /// non-empty secret to the Keychain. Empty secret fields are cleared rather
    /// than left dangling. Custom-header secrets whose row was removed are
    /// deleted so no orphan credential survives.
    func save(_ profile: APIAuthProfile) {
        let meta = profile.metadata
        var list = loadMetadata()
        let existingMeta = list.first { $0.id == meta.id }
        if let index = list.firstIndex(where: { $0.id == meta.id }) {
            list[index] = meta
        } else {
            list.append(meta)
        }
        saveMetadata(list)

        // Retire custom-header secrets whose rows are gone.
        if let old = existingMeta, old.type == .customHeaders {
            let keptIDs = Set(meta.customHeaders.map(\.id))
            for header in old.customHeaders where !keptIDs.contains(header.id) {
                deleteSecret(account: customAccount(profile: meta.id, header: header.id))
            }
        }

        switch meta.type {
        case .none:
            deleteSecret(account: account(for: meta.id))
        case .bearer:
            writeSecret(profile.bearerToken, account: account(for: meta.id))
        case .basic:
            writeSecret(profile.basicPassword, account: account(for: meta.id))
        case .apiKey:
            writeSecret(profile.apiKeyValue, account: account(for: meta.id))
        case .customHeaders:
            for header in meta.customHeaders {
                let value = profile.customValues[header.id] ?? ""
                writeSecret(value, account: customAccount(profile: meta.id, header: header.id))
            }
        }
    }

    func delete(id: UUID) {
        var list = loadMetadata()
        guard let meta = list.first(where: { $0.id == id }) else {
            // Even when metadata was lost/corrupt, still try the base Keychain entry.
            deleteSecret(account: account(for: id))
            return
        }
        list.removeAll { $0.id == id }
        saveMetadata(list)

        deleteSecret(account: account(for: id))
        if meta.type == .customHeaders {
            for header in meta.customHeaders {
                deleteSecret(account: customAccount(profile: id, header: header.id))
            }
        }
    }

    // MARK: - Keychain plumbing

    private func account(for profileID: UUID) -> String {
        profileID.uuidString
    }

    private func customAccount(profile: UUID, header: UUID) -> String {
        "\(profile.uuidString)/h/\(header.uuidString)"
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
        ]
    }

    /// Insert-or-update. An empty value deletes the item (so a cleared field
    /// does not linger in the Keychain).
    private func writeSecret(_ value: String, account: String) {
        guard !account.isEmpty else { return }
        if value.isEmpty {
            deleteSecret(account: account)
            return
        }
        let data = Data(value.utf8)
        let query = baseQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { return }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func loadSecret(account: String) -> String? {
        guard !account.isEmpty else { return nil }
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func deleteSecret(account: String) {
        guard !account.isEmpty else { return }
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}
