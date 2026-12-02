//
//  CleanerAIService.swift
//  jj-type
//
//  "Is this file safe to remove?" — answered by the user's configured OpenAI-
//  compatible provider. Strictly on demand: the detail panel requests one
//  advice per inspected item, nothing is precomputed for the whole scan, and
//  a failure degrades to "no advice" (the panel says so) instead of blocking
//  the cleaner.
//

import Foundation

nonisolated enum CleanerAIService {

    @MainActor static let shared = CleanerAIWorker()

    static let systemPrompt = """
    You are a macOS storage expert helping a user decide whether a file found \
    by a disk cleaner is safe to delete. Answer from the file metadata given.
    Reply with ONE JSON object and nothing else:
    {"level":"safe|caution|keep","summary":"one or two sentences on what this \
    file is for","impact":"what the user loses or must regenerate if deleted"}
    level=safe only for caches, logs, build artefacts or regenerable data. \
    level=caution for anything the user might still want (old downloads, \
    virtual machine images, app data of an app still in use). level=keep for \
    personal documents, photos, mail/credentials or anything irreplaceable.
    Write summary and impact in Simplified Chinese, at most 40 characters each.
    """
}

/// Owns the HTTP client. Deliberately NOT an actor: `AIClient.complete` is a
/// nonisolated async function, and this type is only called from the detail
/// panel's MainActor task, so no shared mutable state needs protecting.
@MainActor
final class CleanerAIWorker {
    private let client = AIClient()

    /// True when the active provider has a stored API key. Cheap enough to
    /// call on every panel open (UserDefaults + Keychain item).
    var isConfigured: Bool {
        Self.credentials() != nil
    }

    private struct Credentials {
        let provider: ProviderConfig
        let apiKey: String
    }

    private static func credentials() -> Credentials? {
        let store = SettingsStore()
        guard let provider = store.activeProvider,
              let key = KeychainStore.loadAPIKey(for: provider.id),
              !key.isEmpty else { return nil }
        return Credentials(provider: provider, apiKey: key)
    }

    /// One advice request. Returns nil for "no provider configured" or any
    /// failure — the caller renders an explanatory line.
    func advice(for item: CleanItem) async -> CleanerAdviceInfo? {
        guard let credentials = Self.credentials() else { return nil }

        var facts: [String] = []
        facts.append("name: \(item.displayName)")
        facts.append("path: \(CleanerFormat.path(item.url))")
        facts.append("size: \(CleanerFormat.size(item.byteSize))")
        facts.append("kind: \(item.isDirectory ? "directory" : "file")")
        facts.append("removal: \(item.policy == .direct ? "permanent" : "moved to Trash")")
        if let access = item.lastAccess {
            facts.append("last used: \(CleanerFormat.relative(access))")
        }
        if let detail = item.detail { facts.append("category: \(detail)") }

        do {
            let reply = try await client.complete(provider: credentials.provider,
                                                  apiKey: credentials.apiKey,
                                                  systemPrompt: CleanerAIService.systemPrompt,
                                                  userPrompt: facts.joined(separator: "\n"),
                                                  jsonMode: true)
            return CleanerAIService.parse(reply)
        } catch {
            CleanerLog.note("AI advice failed for \(item.url.path) :: \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - Parsing

nonisolated extension CleanerAIService {
    /// Tolerant parse: a reasoning model may wrap the object in prose or
    /// fences, so the last balanced `{…}` block wins (same rule as
    /// PromptBuilder's translation parser).
    static func parse(_ raw: String) -> CleanerAdviceInfo? {
        guard let json = extractLastJSONObject(raw),
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let level = CleanerAdviceLevel(rawValue: (object["level"] as? String ?? "").lowercased())
            ?? .caution
        let summary = (object["summary"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let impact = (object["impact"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty || !impact.isEmpty else { return nil }
        return CleanerAdviceInfo(level: level, summary: summary, impact: impact)
    }

    private static func extractLastJSONObject(_ raw: String) -> String? {
        let text = raw.replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
        var depth = 0
        var start: String.Index?
        var candidate: String?
        var inString = false
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if inString {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                continue
            }
            switch character {
            case "\"": inString = true
            case "{":
                if depth == 0 { start = index }
                depth += 1
            case "}":
                depth -= 1
                if depth == 0, let start { candidate = String(text[start...index]) }
            default: break
            }
        }
        return candidate
    }
}
