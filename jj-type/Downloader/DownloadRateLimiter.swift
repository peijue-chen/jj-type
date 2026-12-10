//
//  DownloadRateLimiter.swift
//  jj-type
//
//  One process-wide speed cap shared by every download connection. Connections
//  pace themselves by sleeping on their own URLSession delegate queue, which
//  backpressures the socket without holding up other workers.
//
//  The bucket carries debt as NEGATIVE tokens and a wait never resets it:
//  zeroing the paid part made every sleep earn a fresh burst, and a virtual
//  "available time" reservation silently lost its slot whenever a buffered
//  URLSession callback arrived late (the same second paid several waiters), so
//  a 2 MB/s cap measured ~7 MB/s with four connections. Debt is only repaid by
//  real elapsed time, and idle credit is capped at one burst window.
//

import Foundation

nonisolated final class DownloadRateLimiter: @unchecked Sendable {
    static let shared = DownloadRateLimiter()

    private let lock = NSLock()
    private var bytesPerSecond: Double = 0
    private var tokens: Double = 0
    private var lastRefill: TimeInterval = 0

    private init() {}

    var limit: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return Int64(bytesPerSecond)
    }

    func setBytesPerSecond(_ value: Int64) {
        lock.lock()
        bytesPerSecond = max(0, Double(value))
        tokens = 0
        lastRefill = Self.now()
        lock.unlock()
    }

    /// A paused / removed task discards its in-flight bytes; without this the
    /// debt they incurred would keep throttling the resumed download for
    /// seconds (an 8 MB pause at 1 MB/s charged ~8 s of bandwidth that never
    /// reached disk).
    func resetSchedule() {
        lock.lock()
        tokens = 0
        lastRefill = Self.now()
        lock.unlock()
    }

    /// Accounts `bytes` against the shared budget and returns how long the
    /// caller should sleep (capped at `maxSleep`; unpaid debt survives and is
    /// collected on the next call).
    func consume(_ bytes: Int, maxSleep: TimeInterval = 0.5) -> TimeInterval {
        guard bytes > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        guard bytesPerSecond > 0 else { return 0 }

        let now = Self.now()
        if now > lastRefill {
            let burst = max(bytesPerSecond, 64 * 1024)
            tokens = min(burst, tokens + (now - lastRefill) * bytesPerSecond)
            lastRefill = now
        }

        tokens -= Double(bytes)
        guard tokens < 0 else { return 0 }
        return min(-tokens / bytesPerSecond, maxSleep)
    }

    private static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}
