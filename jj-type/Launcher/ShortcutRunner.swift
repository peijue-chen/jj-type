//
//  ShortcutRunner.swift
//  jj-type
//
//  Lists and runs Apple Shortcuts through the system `/usr/bin/shortcuts`
//  CLI. No Apple Events / Automation grant is involved: the binary is the
//  supported command-line surface. Listing is cached briefly so opening the
//  launcher does not spawn a process on every keystroke.
//

import Darwin
import Foundation

nonisolated enum ShortcutRunner {
    private final class CaptureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stdout = Data()
        private var stderr = Data()

        func setStdout(_ data: Data) {
            lock.lock()
            stdout = data
            lock.unlock()
        }

        func setStderr(_ data: Data) {
            lock.lock()
            stderr = data
            lock.unlock()
        }

        func snapshot() -> (stdout: Data, stderr: Data) {
            lock.lock()
            defer { lock.unlock() }
            return (stdout, stderr)
        }
    }

    private struct Cache {
        let names: [String]
        let date: Date
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: Cache?
    private static let cacheTTL: TimeInterval = 60

    /// Runs the CLI, returning stdout on success.
    private static func run(_ arguments: [String], timeout: TimeInterval = 10) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = arguments
        let output = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = output
        process.standardError = errorPipe
        try process.run()

        // Drain both pipes concurrently: reading only after exit could
        // deadlock when the child fills a pipe buffer, and reading stdout
        // without waiting for the reader raced with `waitUntilExit`.
        let capture = CaptureBox()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = output.fileHandleForReading.readDataToEndOfFile()
            capture.setStdout(data)
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            capture.setStderr(data)
            readers.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(1)
            while process.isRunning && Date() < graceDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        // Wait for EOF on both pipes so the captured data is complete.
        _ = readers.wait(timeout: .now() + 2)
        let captured = capture.snapshot()
        let text = String(data: captured.stdout, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let message = String(data: captured.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "ShortcutRunner", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey:
                                        (message?.isEmpty ?? true) ? "快捷指令执行失败" : (message ?? "")])
        }
        return text
    }

    /// Shortcut names, cached for a minute. Runs off the main thread — call
    /// from a detached task.
    static func list(forceRefresh: Bool = false) -> [String] {
        lock.lock()
        if !forceRefresh, let cache, Date().timeIntervalSince(cache.date) < cacheTTL {
            let names = cache.names
            lock.unlock()
            return names
        }
        lock.unlock()
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/shortcuts"),
              let text = try? run(["list"]) else {
            return []
        }
        let names = text.split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        lock.lock()
        cache = Cache(names: names, date: Date())
        lock.unlock()
        return names
    }

    /// Runs one shortcut by name. Throwing callers surface the message.
    static func run(name: String) throws {
        _ = try run(["run", name], timeout: 120)
    }
}

/// Usage-frequency bookkeeping for launcher ranking (`jjtype.launcher.usage`,
/// deliberately excluded from settings backups). Keys are stable identities:
/// `item:<uuid>`, `app:<path>`, `system:<title>`, `pane:<id>`,
/// `shortcut:<name>`.
enum LauncherUsage {
    private static let key = "jjtype.launcher.usage"

    static func count(for identity: String) -> Int {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Int])?[identity] ?? 0
    }

    /// Small ranking boost: frequent targets rise within equal-quality matches
    /// without drowning out exact name matches (capped at 8).
    static func boost(for identity: String) -> Int {
        min(count(for: identity), 8)
    }

    static func record(_ identity: String) {
        var map = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
        map[identity] = min((map[identity] ?? 0) + 1, 99)
        UserDefaults.standard.set(map, forKey: key)
    }
}
