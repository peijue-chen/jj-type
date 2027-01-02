//
//  APIAuthModels.swift
//  jj-type
//
//  Value model for reusable API authentication profiles (feature B-1). Metadata
//  (name / type / key names / basic username / custom-header names) is a plain
//  Codable shape safe for UserDefaults; every SECRET (bearer token, basic
//  password, api-key value, custom-header value) lives only in the Keychain and
//  is assembled into `APIAuthProfile` at use time. `APIAuthResolver` turns a
//  profile into the concrete header / query injections an outgoing request needs
//  and (for the exporters) carries the secret boundaries so a code export can be
//  redacted to env-var / placeholder form. Everything here is nonisolated value
//  code, so it is unit-testable without touching the UI or the Keychain.
//

import Foundation

// MARK: - Auth type / key location

nonisolated enum APIAuthType: String, Codable, CaseIterable, Sendable {
    case none
    case bearer
    case basic
    case apiKey = "apiKey"
    case customHeaders

    /// Lenient like the rest of the API models: a single unknown raw value must
    /// not fail the whole persisted library decode.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = APIAuthType(rawValue: raw) ?? .none
    }

    var displayName: String {
        switch self {
        case .none: return "无鉴权"
        case .bearer: return "Bearer 令牌"
        case .basic: return "Basic 认证"
        case .apiKey: return "API Key"
        case .customHeaders: return "自定义请求头"
        }
    }

    var symbol: String {
        switch self {
        case .none: return "circle.slash"
        case .bearer: return "key.fill"
        case .basic: return "person.badge.key.fill"
        case .apiKey: return "text.badge.key"
        case .customHeaders: return "line.3.horizontal.decrease.circle.fill"
        }
    }
}

/// Where an API-key profile puts its value.
nonisolated enum APIKeyLocation: String, Codable, CaseIterable, Sendable {
    case header
    case query

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = APIKeyLocation(rawValue: raw) ?? .header
    }

    var displayName: String {
        switch self {
        case .header: return "请求头"
        case .query: return "查询参数"
        }
    }
}

// MARK: - Persisted metadata (NO secrets)

/// One custom-header row's NON-secret half. The value is kept in the Keychain,
/// keyed by the owning profile id plus this row id.
nonisolated struct APIAuthHeaderMeta: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var enabled: Bool = true
    var key: String = ""

    init(id: UUID = UUID(), enabled: Bool = true, key: String = "") {
        self.id = id
        self.enabled = enabled
        self.key = key
    }

    private enum CodingKeys: String, CodingKey { case id, enabled, key }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        key = try container.decodeIfPresent(String.self, forKey: .key) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(key, forKey: .key)
    }
}

/// The shareable / persistable half of a profile. Written to UserDefaults as
/// JSON; contains no secret material by construction.
nonisolated struct APIAuthProfileMetadata: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var type: APIAuthType = .none
    /// API-key: the header name (in-header) or query parameter name (in-query).
    var apiKeyName: String = ""
    var apiKeyLocation: APIKeyLocation = .header
    /// Basic: the username (NOT a secret; the password is Keychain-only).
    var username: String = ""
    var customHeaders: [APIAuthHeaderMeta] = []
    /// True for a profile an import created out of a request's own credential row.
    /// Only these are ever garbage-collected — a hand-made profile is reusable by
    /// design, so deleting one collection must not strip it from another request.
    var imported: Bool = false

    init(id: UUID = UUID(), name: String = "", type: APIAuthType = .none,
         apiKeyName: String = "", apiKeyLocation: APIKeyLocation = .header,
         username: String = "", customHeaders: [APIAuthHeaderMeta] = [],
         imported: Bool = false) {
        self.id = id
        self.name = name
        self.type = type
        self.apiKeyName = apiKeyName
        self.apiKeyLocation = apiKeyLocation
        self.username = username
        self.customHeaders = customHeaders
        self.imported = imported
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, type, apiKeyName, apiKeyLocation, username, customHeaders, imported
    }

    /// Hand-written decode: the synthesized decoder treats every key as required,
    /// and one absent field used to silently wipe an entire settings blob.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        type = try container.decodeIfPresent(APIAuthType.self, forKey: .type) ?? .none
        apiKeyName = try container.decodeIfPresent(String.self, forKey: .apiKeyName) ?? ""
        apiKeyLocation = try container.decodeIfPresent(APIKeyLocation.self, forKey: .apiKeyLocation) ?? .header
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        customHeaders = try container.decodeIfPresent([APIAuthHeaderMeta].self, forKey: .customHeaders) ?? []
        imported = try container.decodeIfPresent(Bool.self, forKey: .imported) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(type, forKey: .type)
        try container.encode(apiKeyName, forKey: .apiKeyName)
        try container.encode(apiKeyLocation, forKey: .apiKeyLocation)
        try container.encode(username, forKey: .username)
        try container.encode(customHeaders, forKey: .customHeaders)
        try container.encode(imported, forKey: .imported)
    }
}

// MARK: - Full profile (metadata + secrets, in memory only)

/// Metadata joined with its Keychain-held secrets. Never persisted as a whole —
/// the store splits it back into metadata (UserDefaults) + secrets (Keychain).
nonisolated struct APIAuthProfile: Identifiable, Equatable, Sendable {
    var metadata: APIAuthProfileMetadata
    var bearerToken: String = ""
    var basicPassword: String = ""
    var apiKeyValue: String = ""
    /// Custom-header id → secret value.
    var customValues: [UUID: String] = [:]

    var id: UUID { metadata.id }
    var name: String { metadata.name }
    var type: APIAuthType { metadata.type }

    init(metadata: APIAuthProfileMetadata) {
        self.metadata = metadata
    }
}

// MARK: - Injection

/// One authentication contribution: a header or query item, carrying the
/// literal prefix, the real secret and the pieces a redacted code export needs.
nonisolated struct APIAuthInjection: Sendable, Equatable {
    enum Target: Sendable, Equatable { case header, query }

    let target: Target
    let name: String
    /// Non-secret prefix, e.g. "Bearer " / "Basic " (empty for a plain key header).
    let prefix: String
    /// The secret itself; nil means this injection has NO secret (fully literal).
    let secret: String?
    /// Environment-variable name used when redacting code ("" when not secret).
    let envVar: String
    /// Placeholder token used when redacting shell ("" when not secret).
    let placeholder: String

    var isSecret: Bool { secret != nil }
    var realValue: String { prefix + (secret ?? "") }
    /// Value shown in a redacted shell command.
    var redactedValue: String { prefix + placeholder }
}

// MARK: - Resolver

nonisolated enum APIAuthResolver {
    /// Derives a shell-safe UPPER_SNAKE env-var base from a profile name, so a
    /// redacted export references something the user recognises. Non-ASCII /
    /// punctuation is dropped; a name with no usable ASCII falls back to "AUTH".
    static func envVarBase(for metadata: APIAuthProfileMetadata) -> String {
        var scalars = ""
        for scalar in metadata.name.unicodeScalars {
            let v = scalar.value
            let isUpper = v >= 65 && v <= 90
            let isLower = v >= 97 && v <= 122
            let isDigit = v >= 48 && v <= 57
            if isUpper || isLower { scalars.unicodeScalars.append(scalar) }
            else if isDigit { scalars.unicodeScalars.append(scalar) }
            else { scalars += "_" }
        }
        var collapsed = scalars.uppercased()
        while collapsed.contains("__") { collapsed = collapsed.replacingOccurrences(of: "__", with: "_") }
        collapsed = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        // An env var cannot start with a digit.
        if let first = collapsed.first, first.isNumber { collapsed = "AUTH_" + collapsed }
        return collapsed.isEmpty ? "AUTH" : String(collapsed.prefix(48))
    }

    /// Turns a full profile into the ordered list of header / query injections.
    static func injections(_ profile: APIAuthProfile) -> [APIAuthInjection] {
        let meta = profile.metadata
        let base = envVarBase(for: meta)
        var result: [APIAuthInjection] = []
        switch meta.type {
        case .none:
            break
        case .bearer:
            let token = profile.bearerToken
            guard !token.isEmpty else { break }
            result.append(APIAuthInjection(target: .header, name: "Authorization",
                                          prefix: "Bearer ", secret: token,
                                          envVar: base + "_TOKEN", placeholder: "<YOUR_TOKEN>"))
        case .basic:
            let credential = base64Basic(user: meta.username, password: profile.basicPassword)
            guard !credential.isEmpty else { break }
            result.append(APIAuthInjection(target: .header, name: "Authorization",
                                          prefix: "Basic ", secret: credential,
                                          envVar: base + "_BASIC", placeholder: "<BASE64_USER_PASSWORD>"))
        case .apiKey:
            let value = profile.apiKeyValue
            let key = meta.apiKeyName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !key.isEmpty else { break }
            let target: APIAuthInjection.Target = meta.apiKeyLocation == .query ? .query : .header
            result.append(APIAuthInjection(target: target, name: key,
                                          prefix: "", secret: value,
                                          envVar: base + "_APIKEY", placeholder: "<YOUR_API_KEY>"))
        case .customHeaders:
            for header in meta.customHeaders where header.enabled {
                let key = header.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                let value = profile.customValues[header.id] ?? ""
                guard !value.isEmpty else { continue }
                let envSuffix = sanitizedEnvSuffix(key)
                result.append(APIAuthInjection(target: .header, name: key,
                                              prefix: "", secret: value,
                                              envVar: base + "_" + envSuffix, placeholder: "<YOUR_SECRET>"))
            }
        }
        return result
    }

    /// Whether attaching this profile actually contributes anything (a bearer
    /// profile with an empty token reads as "无鉴权" in the UI).
    static func isActive(_ profile: APIAuthProfile) -> Bool {
        !injections(profile).isEmpty
    }

    /// Returns a copy of `spec` with the auth headers inserted and auth query
    /// items appended to the URL. Used ONLY for the outgoing execution copy —
    /// the persisted spec keeps just the profile reference. A user header with
    /// the same (case-insensitive) name wins, so an auth value never duplicates
    /// or overrides a header the user set on purpose.
    static func applyAuth(_ spec: APIRequestSpec, injections: [APIAuthInjection]) -> APIRequestSpec {
        guard !injections.isEmpty else { return spec }
        var out = spec
        let existing = Set(spec.activeHeaders.map { $0.key.lowercased() })
        for injection in injections where injection.target == .header {
            guard !existing.contains(injection.name.lowercased()) else { continue }
            out.headers.append(APIHeader(enabled: true, key: injection.name, value: injection.realValue))
        }
        let queryInjections = injections.filter { $0.target == .query }
        if !queryInjections.isEmpty {
            var newURL = out.url
            for injection in queryInjections {
                newURL = APIAuthResolver.appendingQuery(to: newURL, name: injection.name,
                                                        value: injection.realValue)
            }
            out.url = newURL
        }
        return out
    }

    /// Appends a query item before any `#fragment`; the old `contains("?")` check put
    /// credentials after `#`, where the server never sees them.
    static func appendingQuery(to url: String, name: String, value: String) -> String {
        let parts = url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let base = String(parts[0])
        let fragment = parts.count > 1 ? "#" + parts[1] : ""
        let separator: String
        if base.hasSuffix("?") || base.hasSuffix("&") { separator = "" }
        else { separator = base.contains("?") ? "&" : "?" }
        return base + separator + FormEncoding.encode(name) + "="
            + FormEncoding.encode(value) + fragment
    }

    /// `user:pass` → base64. An empty pair on both sides yields "" so the caller
    /// drops the auth (a lone username with no password still encodes, matching
    /// curl's `-u user:` behaviour).
    static func base64Basic(user: String, password: String) -> String {
        guard !user.isEmpty || !password.isEmpty else { return "" }
        let raw = user + ":" + password
        return Data(raw.utf8).base64EncodedString()
    }

    private static func sanitizedEnvSuffix(_ key: String) -> String {
        var out = ""
        for scalar in key.unicodeScalars {
            let v = scalar.value
            let isAlpha = (65...90).contains(v) || (97...122).contains(v)
            let isDigit = (48...57).contains(v)
            if isAlpha { out.unicodeScalars.append(scalar) }
            else if isDigit { out.unicodeScalars.append(scalar) }
            else { out += "_" }
        }
        out = out.uppercased()
        while out.contains("__") { out = out.replacingOccurrences(of: "__", with: "_") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return out.isEmpty ? "HEADER" : out
    }
}
