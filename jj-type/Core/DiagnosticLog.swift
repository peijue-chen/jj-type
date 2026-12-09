//
//  DiagnosticLog.swift
//  jj-type
//
//  File-backed diagnostics for flows whose failure is otherwise invisible
//  (a release build's NSLog goes to a discarded stderr and does not reach
//  the unified log — verified on this macOS; the Xcode Debug build DOES
//  appear in `log show`, which is why issues only reproduce "in the wild").
//  Same convention as FinderTerminal.note(): append + 256 KB rotation.
//

import Foundation

enum DiagnosticLog {
    static let logURL: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
        let directory = base.appendingPathComponent("Logs/JJType", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("ai.log")
    }()

    // Logs are read by the user, so stamp them in Beijing time — the default
    // ISO8601 formatter emits UTC ("Z") and looked 8 hours off.
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return formatter
    }()

    /// NSLog is kept for Xcode runs; the file line is the durable trace.
    static func note(_ message: String) {
        write(message, to: logURL, tag: "AI")
    }

    /// Same append + 256 KB rotation, into a separate log file in the same
    /// directory. Used by flows that keep their own trace (e.g. input-source.log)
    /// so they do not pollute ai.log.
    static func note(_ message: String, file: String) {
        let url = logURL.deletingLastPathComponent().appendingPathComponent(file)
        write(message, to: url, tag: (file as NSString).deletingPathExtension)
    }

    private static func write(_ message: String, to url: URL, tag: String) {
        NSLog("[JJType][\(tag)] %@", message)
        guard let data = (formatter.string(from: Date()) + " " + message + "\n").data(using: .utf8) else {
            return
        }
        let manager = FileManager.default
        let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        if size > 256 * 1024 {
            try? data.write(to: url)
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
