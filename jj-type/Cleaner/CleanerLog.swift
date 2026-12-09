//
//  CleanerLog.swift
//  jj-type
//
//  Durable audit trail for destructive operations. A release build's NSLog
//  never reaches the unified log (see DiagnosticLog), so every deletion is
//  appended to ~/Library/Logs/JJType/cleaner.log with the same 256 KB
//  rotation policy. Only paths, policies and outcomes are recorded — never
//  file contents.
//

import Foundation

nonisolated enum CleanerLog {
    static let logURL: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
        let directory = base.appendingPathComponent("Logs/JJType", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("cleaner.log")
    }()

    // Beijing time, not the ISO8601 default UTC ("Z").
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return formatter
    }()

    static func note(_ message: String) {
        NSLog("[JJType][Cleaner] %@", message)
        guard let data = (formatter.string(from: Date()) + " " + message + "\n").data(using: .utf8)
        else { return }
        let manager = FileManager.default
        let size = (try? manager.attributesOfItem(atPath: logURL.path))?[.size] as? Int ?? 0
        if size > 256 * 1024 {
            try? data.write(to: logURL)
            return
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logURL)
        }
    }
}
