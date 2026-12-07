//
//  AppIndex.swift
//  jj-type
//
//  Cached list of installed .app bundles, so the launcher can find any
//  application the user types — not only the ones they added by hand.
//

import AppKit

struct DiscoveredApp: Equatable, Sendable {
    let name: String
    let url: URL
    /// Symlink-resolved real path. De-duplication against configured launch
    /// items must compare REAL locations: `/Applications/Safari.app` is only a
    /// symlink into the system cryptex, so the visible path is not unique.
    let canonicalPath: String
    /// Lower-cased extra search keys: pinyin of a Chinese display name plus a
    /// small curated table. Lets `yao` / `钥匙串` hit system apps that ship an
    /// English bundle name ("Keychain Access"). Empty when no alias applies.
    let aliases: String
}

/// `nonisolated` on the type (SE-0449) opts this helper out of the project-wide
/// MainActor default: the directory scan must run off the main thread.
nonisolated final class AppIndex: @unchecked Sendable {
    static let shared = AppIndex()

    /// The scan is a plain directory walk; the lock only protects the cache
    /// (`@unchecked Sendable` is justified by it).
    private let lock = NSLock()
    private var cached: [DiscoveredApp]?
    private var cachedAt: Date?
    /// An app installed while JJType is running must show up without a relaunch;
    /// one walk costs ~35 ms on a background queue, so a short TTL is cheap.
    private static let maxAge: TimeInterval = 300

    func apps() -> [DiscoveredApp] {
        lock.lock()
        defer { lock.unlock() }
        if let cached, let cachedAt, Date().timeIntervalSince(cachedAt) < Self.maxAge {
            return cached
        }
        let scanned = Self.scan()
        cached = scanned
        cachedAt = Date()
        return scanned
    }

    /// Standard install locations. `/System/Cryptexes/...` is where Safari and a
    /// few system apps actually live since Ventura — `/Applications/Safari.app`
    /// is only a symlink to it.
    private static let roots = [
        "/Applications",
        "/Applications/Utilities",
        "/System/Applications",
        "/System/Applications/Utilities",
        // CoreServices ships several system utilities that are NOT linked into
        // /System/Applications: Keychain Access, Wireless Diagnostics, Migration
        // Assistant, … — without this root they were entirely unsearchable.
        "/System/Library/CoreServices/Applications",
        "/System/Cryptexes/App/System/Applications",
        "/System/Cryptexes/App/System/Applications/Utilities",
        NSHomeDirectory() + "/Applications",
    ]

    private static func scan() -> [DiscoveredApp] {
        var seen = Set<String>()
        var result: [DiscoveredApp] = []
        for root in roots {
            for path in bundlePaths(in: root) {
                // Deduplicate by the REAL location: a symlinked bundle must not
                // appear twice, and the first (user-visible) path wins.
                let canonical = URL(fileURLWithPath: path)
                    .resolvingSymlinksInPath().standardizedFileURL.path
                guard seen.insert(canonical).inserted else { continue }
                var name = FileManager.default.displayName(atPath: path)
                if name.lowercased().hasSuffix(".app") { name = String(name.dropLast(4)) }
                guard !name.isEmpty else { continue }
                result.append(DiscoveredApp(name: name,
                                            url: URL(fileURLWithPath: path),
                                            canonicalPath: canonical,
                                            aliases: Self.aliases(forPath: path, displayName: name)))
            }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `.app` bundles directly inside `directory` plus ONE nesting level (vendors
    /// ship `/Applications/Foo/Foo.app`).
    ///
    /// Uses the path/string API on purpose: the URL-based
    /// `contentsOfDirectory(at:includingPropertiesForKeys:options:)` silently
    /// drops SYMLINK entries here, which made Safari undiscoverable.
    private static func bundlePaths(in directory: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory)
        else { return [] }
        var bundles: [String] = []
        var subdirectories: [String] = []
        for name in names where !name.hasPrefix(".") {
            let path = (directory as NSString).appendingPathComponent(name)
            if name.lowercased().hasSuffix(".app") {
                bundles.append(path)
            } else if name != "Contents" {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                   isDirectory.boolValue {
                    subdirectories.append(path)
                }
            }
        }
        for subdirectory in subdirectories {
            guard let nested = try? FileManager.default.contentsOfDirectory(atPath: subdirectory)
            else { continue }
            for name in nested where name.lowercased().hasSuffix(".app") && !name.hasPrefix(".") {
                bundles.append((subdirectory as NSString).appendingPathComponent(name))
            }
        }
        return bundles
    }

    // MARK: - Search aliases

    /// Combined extra search keys for one app: pinyin of a Chinese display name
    /// plus a curated table for system apps whose bundle name is English but
    /// which users know by their Chinese name. Keyed by bundle file name so no
    /// per-app Info.plist read is needed during the scan.
    private static func aliases(forPath path: String, displayName name: String) -> String {
        var parts: [String] = []
        if let pinyin = pinyinAliases(name) { parts.append(pinyin) }
        let fileName = (path as NSString).lastPathComponent.lowercased()
        if let curated = curatedAliases[fileName] { parts.append(curated) }
        return parts.joined(separator: " ").lowercased()
    }

    /// "钥匙串访问" → "yao shi chuan fang wen yscfw". Returns nil for pure-ASCII
    /// names (their display name already matches), so the transform only runs
    /// for apps that actually need it.
    private static func pinyinAliases(_ name: String) -> String? {
        guard name.unicodeScalars.contains(where: { $0.value > 0x7F }) else { return nil }
        let mutable = NSMutableString(string: name)
        CFStringTransform(mutable as CFMutableString, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable as CFMutableString, nil, kCFStringTransformStripDiacritics, false)
        let spoken = (mutable as String).lowercased()
        let compact = spoken.replacingOccurrences(of: " ", with: "")
        let initials = spoken.split(separator: " ").compactMap(\.first).map(String.init).joined()
        var forms = [spoken]
        if compact != spoken { forms.append(compact) }
        if !initials.isEmpty { forms.append(initials) }
        return forms.joined(separator: " ")
    }

    /// Curated aliases for apps the system names in English but users search in
    /// Chinese / pinyin. Extend deliberately — one entry per app.
    private static let curatedAliases: [String: String] = [
        "keychain access.app": "钥匙串访问 钥匙串 keychain yao shi chuan fang wen yaoshi yaoshichuanfangwen yscfw",
    ]
}
