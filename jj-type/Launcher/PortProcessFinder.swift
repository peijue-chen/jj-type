//
//  PortProcessFinder.swift
//  jj-type
//
//  `:8080` / `port 8080` / `端口 8080` in the launcher lists the processes
//  listening on that TCP port via `/usr/sbin/lsof` and can terminate them
//  after an explicit confirmation. All process work runs off the main thread.
//

import Foundation

struct PortProcess: Equatable {
    let pid: Int32
    let command: String
}

nonisolated enum PortProcessFinder {
    /// Parses the launcher query into a TCP port, or nil when it is not a
    /// port-lookup query.
    static func port(fromQuery query: String) -> Int? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var digits: Substring?
        if trimmed.hasPrefix(":") {
            digits = trimmed.dropFirst()
        } else {
            let lower = trimmed.lowercased()
            if lower.hasPrefix("port") {
                let rest = trimmed.dropFirst(4)
                if rest.first == " " || rest.first == ":" || rest.first == "　" {
                    digits = rest.dropFirst()
                } else if let first = rest.first, first.isNumber {
                    digits = rest
                }
            } else if trimmed.hasPrefix("端口") {
                let rest = trimmed.dropFirst(2)
                digits = rest.first == " " || rest.first == "　" ? rest.dropFirst() : rest
            }
        }
        guard let digits else { return nil }
        let text = digits.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(text), (1...65535).contains(value) else { return nil }
        return value
    }

    /// Processes listening on `port` (lsof `-Fpc` field output). Runs off the
    /// main thread.
    static func listeners(on port: Int) -> [PortProcess] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        var result: [PortProcess] = []
        var currentPid: Int32?
        var currentCommand = ""
        for line in text.split(whereSeparator: \.isNewline) {
            guard let first = line.first else { continue }
            let value = String(line.dropFirst())
            switch first {
            case "p":
                if let pid = currentPid {
                    result.append(PortProcess(pid: pid, command: currentCommand))
                }
                currentPid = Int32(value)
                currentCommand = ""
            case "c":
                currentCommand = value
            default:
                break
            }
        }
        if let pid = currentPid {
            result.append(PortProcess(pid: pid, command: currentCommand))
        }
        // Dedupe by pid (lsof may list the same process on several sockets).
        var seen = Set<Int32>()
        return result.filter { seen.insert($0.pid).inserted }
    }

    /// Sends SIGTERM to the given pid; returns nil on success or an error text.
    static func terminate(pid: Int32) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/kill")
        process.arguments = ["\(pid)"]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return error.localizedDescription
        }
        guard process.terminationStatus == 0 else {
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (message?.isEmpty ?? true) ? "结束进程失败（退出码 \(process.terminationStatus)）" : (message ?? "")
        }
        return nil
    }
}
