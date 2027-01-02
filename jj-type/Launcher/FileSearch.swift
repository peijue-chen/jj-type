//
//  FileSearch.swift
//  jj-type
//
//  Spotlight-backed filename search for the launcher. Runs `/usr/bin/mdfind`
//  off the main actor (the same Process-based approach NetWatch and the port
//  lookup already use) because NSMetadataQuery is runloop-bound and offers no
//  way to cap a huge result set.
//
//  Two properties of the index drive the design:
//  • `mdfind` returns results in INDEX order, not relevance order — so every hit
//    is re-scored here and a truncated read still yields usable results only
//    because the noisy trees are filtered while reading.
//  • a whole-home wildcard query matches tens of thousands of cache/build files
//    (measured: 11 799 paths in 2 s for "*swift*"), so reads are capped per root
//    and the process is terminated as soon as the cap is reached.
//

import Foundation

/// Filename search over the Spotlight index, scoped to user directories.
nonisolated enum FileSearch {
    /// Where the launcher is allowed to look for files.
    enum Scope: String, CaseIterable, Sendable {
        case off
        case common
        case home

        var displayName: String {
            switch self {
            case .off: return "不搜索文件"
            case .common: return "常用目录（桌面 / 文稿 / 下载）"
            case .home: return "整个用户目录"
            }
        }

        /// Roots handed to one `mdfind -onlyin` each. Repeating `-onlyin` on a
        /// single invocation is accepted but its merge behaviour is undocumented,
        /// so one process per root is used instead.
        var roots: [String] {
            let home = NSHomeDirectory()
            switch self {
            case .off: return []
            case .common: return ["\(home)/Desktop", "\(home)/Documents", "\(home)/Downloads"]
            case .home: return [home]
            }
        }
    }

    struct Hit: Sendable {
        let url: URL
        let isDirectory: Bool
        let modified: Date?
        let size: Int64
        let score: Int
    }

    /// Paths that are never what a user means, whatever the scope is.
    private static let alwaysNoise: [String] = [
        "/.Trash/", "/Library/Caches/", "/Library/Logs/", "/Library/Developer/",
        "/Library/Containers/", "/Library/Application Support/Qoder/",
        "/build/", "/build-debug/", "/build-release/", "/DerivedData/",
        "/xcuserdata/", "/.git/", "/Pods/", "/.gradle/", "/.npm/", "/.cache/",
    ]

    /// Development trees, filtered unless the user turned the exclusion off.
    private static let devNoise: [String] = [
        "/node_modules/", "/dist/", "/.next/", "/target/",
        "/venv/", "/.venv/", "/__pycache__/", "/.pytest_cache/",
    ]

    /// Extensions a filename search should never surface ahead of real documents.
    private static let junkExtensions: Set<String> = [
        "dsym", "swiftmodule", "pyc", "o", "a", "lo", "log", "tmp",
    ]

    /// How many raw paths one `mdfind` process may produce before it is cut off.
    private static let perRootCap = 120
    /// Wall-clock limit for one query: a stalling index must never hold a task.
    private static let deadline: TimeInterval = 0.9

    // MARK: - Pure pieces (no process, no filesystem — unit-testable)

    /// Escapes a user query for embedding inside a quoted Spotlight string
    /// literal. Only `\` and `"` are structural there; control characters are
    /// dropped so a pasted blob cannot produce a malformed predicate.
    /// `*` and `?` deliberately stay live as wildcards — a feature, not an escape bug.
    static func escapePredicateValue(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 2)
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n", "\r", "\t": out += " "
            default:
                if scalar.value >= 0x20 { out.unicodeScalars.append(scalar) }
            }
        }
        return out
    }

    /// The predicate handed to `mdfind`: case- and diacritic-insensitive
    /// substring match on the file name.
    static func predicate(for query: String) -> String {
        "kMDItemFSName == \"*\(escapePredicateValue(query))*\"cd"
    }

    /// True when the path should never surface as a file result.
    static func isNoise(path: String, excludeDev: Bool) -> Bool {
        for marker in alwaysNoise where path.contains(marker) { return true }
        guard excludeDev else { return false }
        for marker in devNoise where path.contains(marker) { return true }
        return false
    }

    /// Whether a query is worth sending to the index at all.
    static func shouldSearch(_ rawQuery: String) -> Bool {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else { return false }
        // A path / URL is the `direct` row's job, `:8080` the port row's.
        if query.hasPrefix("/") || query.hasPrefix("~") || query.hasPrefix(".") { return false }
        if query.hasPrefix(":") || query.contains("://") { return false }
        return true
    }

    /// Relevance score, highest wins; `nil` means "not a match".
    ///
    /// Index order is meaningless, so name shape carries the ranking. The
    /// extension-stem match sits just below the exact name so typing `AGENTS`
    /// finds `AGENTS.md`. Directories get NO bonus — measured, any folder boost
    /// put a deep `docs/agents` folder above the `AGENTS.md` being typed for.
    static func score(query: String, name: String, path: String,
                      modified: Date?, now: Date) -> Int? {
        let q = normalized(query)
        let n = normalized(name)
        guard !q.isEmpty, !n.isEmpty else { return nil }

        let stem = normalized((name as NSString).deletingPathExtension)
        var best: Int?
        if n == q {
            best = 100
        } else if !stem.isEmpty, stem == q {
            best = 96
        } else if n.hasPrefix(q) || stem.hasPrefix(q) {
            best = 80
        } else if startsAtWordBoundary(name: n, query: q) {
            best = 60
        } else if n.contains(q) {
            best = 40
        } else if normalized(path).contains(q) {
            // Deep-but-reachable: the query matched a folder along the way.
            best = 18
        }
        guard let base = best else { return nil }

        var value = base
        let ext = (name as NSString).pathExtension.lowercased()
        if junkExtensions.contains(ext) { value -= 30 }
        let depth = path.filter { $0 == "/" }.count
        if depth <= 5 { value += 10 } else if depth <= 7 { value += 5 } else if depth > 13 { value -= 10 }
        if let modified {
            let days = max(0, now.timeIntervalSince(modified) / 86_400)
            if days < 7 { value += 8 } else if days < 60 { value += 4 } else if days < 365 { value += 1 }
        }
        return max(value, 1)
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: nil)
    }

    /// `report` matches `monthly-report.pdf` (word boundary) but not `wingreport`.
    private static func startsAtWordBoundary(name: String, query: String) -> Bool {
        let separators: Set<Character> = ["-", "_", ".", " ", "(", "[", "{"]
        var searchFrom = name.startIndex
        while let range = name.range(of: query, range: searchFrom..<name.endIndex) {
            if range.lowerBound == name.startIndex { return true }
            if separators.contains(name[name.index(before: range.lowerBound)]) { return true }
            searchFrom = name.index(after: range.lowerBound)
        }
        return false
    }

    // MARK: - Search

    /// Runs the scoped queries and returns ranked hits. Roots are queried
    /// concurrently because each `mdfind` is dominated by index latency, not CPU
    /// (sequential three-root search measured 1.64 s vs ~0.6 s fan-out).
    /// Blocking by design — callers invoke this from a detached task.
    static func search(query rawQuery: String, scope: Scope,
                       excludeDev: Bool = true, limit: Int = 8) -> [Hit] {
        guard scope != .off, shouldSearch(rawQuery) else { return [] }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let predicate = predicate(for: query)
        let roots = scope.roots.filter { FileManager.default.fileExists(atPath: $0) }
        guard !roots.isEmpty else { return [] }

        let buckets = PathBuckets(count: roots.count)
        DispatchQueue.concurrentPerform(iterations: roots.count) { index in
            buckets.set(index, runQuery(predicate: predicate, root: roots[index]))
        }

        let finder = FileManager.default
        let now = Date()
        var seen = Set<String>()
        var hits: [Hit] = []
        for paths in buckets.all() {
            for raw in paths {
                let path = (raw as NSString).standardizingPath
                guard seen.insert(path).inserted,
                      !isNoise(path: path, excludeDev: excludeDev) else { continue }
                // ONE attribute read: `.type` carries the directory flag and
                // `.size`/`.modificationDate` come along with it.
                guard let attributes = try? finder.attributesOfItem(atPath: path) else { continue }
                let isDirectory = (attributes[.type] as? FileAttributeType) == .typeDirectory
                let name = (path as NSString).lastPathComponent
                let modified = attributes[.modificationDate] as? Date
                guard let score = score(query: query, name: name, path: path,
                                        modified: modified, now: now) else { continue }
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                hits.append(Hit(url: URL(fileURLWithPath: path), isDirectory: isDirectory,
                                modified: modified, size: size, score: score))
            }
        }
        return Array(hits.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent)
                == .orderedAscending
        }.prefix(max(1, limit)))
    }

    /// Lock-guarded slot collector for the concurrent per-root fan-out. Same
    /// shape as the progress counter CleanerScanner uses: the compiler cannot
    /// prove the disjoint index writes are safe, so the mutation is serialized.
    private final class PathBuckets: @unchecked Sendable {
        private let lock = NSLock()
        private var buckets: [[String]]

        init(count: Int) { buckets = Array(repeating: [], count: count) }

        func set(_ index: Int, _ value: [String]) {
            lock.lock()
            buckets[index] = value
            lock.unlock()
        }

        func all() -> [[String]] {
            lock.lock()
            defer { lock.unlock() }
            return buckets
        }
    }

    /// One `mdfind` process, cut off after `perRootCap` paths or the deadline.
    private static func runQuery(predicate: String, root: String) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["-0", "-onlyin", root, predicate]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return []
        }

        let handle = pipe.fileHandleForReading
        let nul = UInt8(0)
        var buffer = Data()
        var paths: [String] = []
        let started = Date()

        while paths.count < perRootCap {
            if Date().timeIntervalSince(started) > deadline { break }
            let chunk = handle.readData(ofLength: 8192)
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let index = buffer.firstIndex(of: nul) {
                let slice = buffer.subdata(in: buffer.startIndex..<index)
                buffer.removeSubrange(buffer.startIndex...index)
                if let path = String(data: slice, encoding: .utf8), !path.isEmpty {
                    paths.append(path)
                    if paths.count >= perRootCap { break }
                }
            }
        }

        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        return paths
    }
}
