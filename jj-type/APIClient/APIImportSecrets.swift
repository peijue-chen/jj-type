//
//  APIImportSecrets.swift
//  jj-type
//
//  An imported collection arrives with its credentials ALREADY resolved: Postman
//  substitutes `{{token}}` before export and a cURL command spells out
//  `-H "Authorization: Bearer …"`. Left as-is, that token is stored as part of the
//  request spec — plaintext in UserDefaults, which is the one place the project's
//  secret rule forbids — and it also escapes the export redaction path, because
//  the exporter only knows how to hide a secret that lives in an auth profile.
//
//  This pass moves each credential row into a Keychain-backed `APIAuthProfile`
//  and points the request at it, so what gets persisted is an id. The rows a
//  single profile cannot express (a second key on the same request) stay inline
//  rather than being dropped: an import must never change what a request sends.
//
//  Pure and synchronous, so `jj-typeTests` pins the split rules without a window
//  or a Keychain.
//

import Foundation

nonisolated enum APIImportSecrets {
    /// Header names whose value is credential material. An explicit list on
    /// purpose: a name-pattern match would sweep up idempotency and tracing
    /// headers, and a wrongly-stripped header silently changes the request.
    static let credentialHeaderNames: Set<String> = [
        "authorization", "proxy-authorization",
        "x-api-key", "x-apikey", "apikey", "api-key",
        "x-auth-token", "auth-token", "authtoken",
        "x-access-token", "x-refresh-token",
    ]

    /// Query parameters that carry a credential — Postman's `apikey` with
    /// `in: "query"` is the case that used to land in the stored URL.
    static let credentialQueryNames: Set<String> = [
        "apikey", "api_key", "api-key", "token", "access_token", "auth_token",
        "refresh_token", "client_secret", "secret", "password",
    ]

    struct Outcome: Sendable {
        /// Credential rows removed, `authProfileID` set to `profile?.id`.
        let spec: APIRequestSpec
        let profile: APIAuthProfile?
        /// Names that stayed inline because one profile carries one scheme.
        let keptInline: [String]
    }

    static func isCredentialHeader(_ key: String) -> Bool {
        credentialHeaderNames.contains(key.trimmingCharacters(in: .whitespaces).lowercased())
    }

    static func isCredentialQuery(_ key: String) -> Bool {
        credentialQueryNames.contains(key.trimmingCharacters(in: .whitespaces).lowercased())
    }

    // MARK: - One request

    static func extract(from input: APIRequestSpec, profileName: String) -> Outcome {
        // `enabled` is part of the gate: a header the user switched OFF is not sent,
        // so moving it into a profile would make a dead credential live again.
        let headers = input.headers.filter {
            $0.enabled && isCredentialHeader($0.key)
                && !$0.value.trimmingCharacters(in: .whitespaces).isEmpty
        }
        let params = APIQueryParams.parse(from: input.url)
        let queries = params.filter {
            $0.enabled && isCredentialQuery($0.key)
                && !$0.value.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard !headers.isEmpty || !queries.isEmpty else {
            return Outcome(spec: input, profile: nil, keptInline: [])
        }

        var takenHeaders: [APIHeader] = []
        var takenQueries: [APIBodyField] = []
        var kept: [String] = []
        var profile: APIAuthProfile?

        if let authorization = headers.first(where: { isAuthorization($0.key) }) {
            profile = profileFromAuthorization(authorization.value, name: profileName)
            takenHeaders = [authorization]
            kept = headers.filter { $0.id != authorization.id }.map(\.key) + queries.map(\.key)
        } else if headers.count == 1 && queries.isEmpty {
            profile = apiKeyProfile(key: headers[0].key, value: headers[0].value,
                                    location: .header, name: profileName)
            takenHeaders = [headers[0]]
        } else if headers.isEmpty && queries.count == 1 {
            profile = apiKeyProfile(key: queries[0].key, value: queries[0].value,
                                    location: .query, name: profileName)
            takenQueries = [queries[0]]
        } else if !headers.isEmpty {
            profile = customHeaderProfile(headers: headers, name: profileName)
            takenHeaders = headers
            kept = queries.map(\.key)
        } else {
            profile = apiKeyProfile(key: queries[0].key, value: queries[0].value,
                                    location: .query, name: profileName)
            takenQueries = [queries[0]]
            kept = Array(queries.dropFirst().map(\.key))
        }

        var spec = input
        if !takenHeaders.isEmpty {
            let ids = Set(takenHeaders.map(\.id))
            spec.headers = spec.headers.filter { !ids.contains($0.id) }
        }
        if !takenQueries.isEmpty {
            let ids = Set(takenQueries.map(\.id))
            spec.url = APIQueryParams.apply(params.filter { !ids.contains($0.id) }, to: input.url)
        }
        spec.authProfileID = profile?.id
        return Outcome(spec: spec, profile: profile, keptInline: kept)
    }

    // MARK: - A whole collection tree

    struct TreeOutcome: Sendable {
        let collections: [APICollection]
        /// Save each of these (metadata → UserDefaults, secret → Keychain).
        let profiles: [APIAuthProfile]
        /// Import warnings, in Chinese: what moved where and what stayed inline.
        let notes: [String]
    }

    static func extract(from collections: [APICollection]) -> TreeOutcome {
        var collector = Collector()
        var rebuilt: [APICollection] = []
        for collection in collections {
            var requests: [APISavedRequest] = []
            for request in collection.requests { requests.append(collector.rewrite(request)) }
            var folders: [APIFolder] = []
            for folder in collection.folders { folders.append(collector.rewrite(folder)) }
            rebuilt.append(APICollection(id: collection.id, name: collection.name,
                                         requests: requests, folders: folders))
        }
        return TreeOutcome(collections: rebuilt, profiles: collector.profiles, notes: collector.notes)
    }

    /// Collects the profiles found while walking the tree; a struct so the walk
    /// stays a plain value pass a test can call directly.
    private struct Collector {
        var profiles: [APIAuthProfile] = []
        var notes: [String] = []

        mutating func rewrite(_ request: APISavedRequest) -> APISavedRequest {
            let outcome = extract(from: request.spec, profileName: "\(request.name) 导入凭证")
            if let profile = outcome.profile {
                profiles.append(profile)
                var line = "「\(request.name)」的凭证已移入认证档案（Keychain）"
                if !outcome.keptInline.isEmpty {
                    line += "；\(outcome.keptInline.joined(separator: "、")) 仍保留在请求内"
                        + "（一个请求只能挂一个认证档案）"
                }
                notes.append(line)
            }
            return APISavedRequest(id: request.id, name: request.name, spec: outcome.spec)
        }

        mutating func rewrite(_ folder: APIFolder) -> APIFolder {
            var requests: [APISavedRequest] = []
            for request in folder.requests { requests.append(rewrite(request)) }
            var folders: [APIFolder] = []
            for child in folder.folders { folders.append(rewrite(child)) }
            return APIFolder(id: folder.id, name: folder.name, requests: requests, folders: folders)
        }
    }

    // MARK: - Garbage collection

    /// Every auth-profile id a collection tree still references (nested folders
    /// included). The caller adds open tabs on top of this.
    static func referencedProfileIDs(in collections: [APICollection]) -> Set<UUID> {
        var ids = Set<UUID>()
        for collection in collections {
            for request in collection.requests {
                if let id = request.spec.authProfileID { ids.insert(id) }
            }
            for folder in collection.folders { collectReferences(folder, into: &ids) }
        }
        return ids
    }

    private static func collectReferences(_ folder: APIFolder, into ids: inout Set<UUID>) {
        for request in folder.requests {
            if let id = request.spec.authProfileID { ids.insert(id) }
        }
        for child in folder.folders { collectReferences(child, into: &ids) }
    }

    /// Which profiles a deletion may remove. ONLY import-generated ones, and only
    /// once nothing references them: a hand-made profile is reusable on purpose, so
    /// deleting one collection must never strip the credential another request
    /// points at. `APIAuthStore.delete` takes the Keychain entry with the metadata.
    static func collectDeletions(profiles: [APIAuthProfileMetadata],
                                 referenced: Set<UUID>) -> [UUID] {
        profiles.filter { $0.imported && !referenced.contains($0.id) }.map(\.id)
    }

    // MARK: - Profile shapes

    private static func isAuthorization(_ key: String) -> Bool {
        key.trimmingCharacters(in: .whitespaces).lowercased() == "authorization"
    }

    private static func profileFromAuthorization(_ value: String, name: String) -> APIAuthProfile? {
        let pieces = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
        let scheme = (pieces.first ?? "").lowercased()
        let body = pieces.count > 1 ? pieces[1] : ""
        if scheme == "bearer", !body.isEmpty {
            var profile = APIAuthProfile(metadata: APIAuthProfileMetadata(name: name, type: .bearer, imported: true))
            profile.bearerToken = body
            return profile
        }
        if scheme == "basic", !body.isEmpty,
           let data = Data(base64Encoded: body),
           let decoded = String(data: data, encoding: .utf8),
           let colon = decoded.firstIndex(of: ":") {
            var profile = APIAuthProfile(metadata: APIAuthProfileMetadata(name: name, type: .basic, imported: true))
            profile.metadata.username = String(decoded[..<colon])
            profile.basicPassword = String(decoded[decoded.index(after: colon)...])
            return profile
        }
        // Digest, AWS4-HMAC-SHA256, a bare token — the value is the credential, so
        // keep the whole literal as a Keychain-held custom header.
        return customHeaderProfile(
            headers: [APIHeader(enabled: true, key: "Authorization", value: value)],
            name: name)
    }

    private static func apiKeyProfile(key: String, value: String,
                                      location: APIKeyLocation, name: String) -> APIAuthProfile {
        var profile = APIAuthProfile(metadata: APIAuthProfileMetadata(
            name: name, type: .apiKey,
            apiKeyName: key.trimmingCharacters(in: .whitespaces),
            apiKeyLocation: location, imported: true))
        profile.apiKeyValue = value
        return profile
    }

    private static func customHeaderProfile(headers: [APIHeader], name: String) -> APIAuthProfile {
        let rows = headers.map {
            APIAuthHeaderMeta(enabled: $0.enabled,
                              key: $0.key.trimmingCharacters(in: .whitespaces))
        }
        var profile = APIAuthProfile(metadata: APIAuthProfileMetadata(
            name: name, type: .customHeaders, customHeaders: rows, imported: true))
        for (row, header) in zip(rows, headers) {
            profile.customValues[row.id] = header.value
        }
        return profile
    }
}
