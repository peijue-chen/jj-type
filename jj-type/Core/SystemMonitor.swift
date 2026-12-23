//
//  SystemMonitor.swift
//  jj-type
//
//  Optional menu-bar system monitor: CPU usage (host_processor_info), memory
//  pressure percentage (host_statistics64) and live network throughput
//  (getifaddrs). Disabled by default; the status item stays square (icon only)
//  until the user enables it and picks at least one metric in 通用 settings.
//

import Darwin
import Foundation

nonisolated enum SystemMonitorPreferences {
    static let enabledKey = "jjtype.monitor.enabled"
    static let cpuKey = "jjtype.monitor.cpu"
    static let memoryKey = "jjtype.monitor.memory"
    static let networkKey = "jjtype.monitor.network"

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static var showCPU: Bool { UserDefaults.standard.bool(forKey: cpuKey) }
    static var showMemory: Bool { UserDefaults.standard.bool(forKey: memoryKey) }
    static var showNetwork: Bool { UserDefaults.standard.bool(forKey: networkKey) }
}

extension Notification.Name {
    static let jjTypeSystemMonitorChanged = Notification.Name("jjtype.systemMonitor.changed")
}

@MainActor
final class SystemMonitor {
    static let shared = SystemMonitor()

    /// Text shown next to the menu-bar icon, e.g. "CPU 23%  内存 61%  ↓1.2MB/s ↑30KB/s".
    private(set) var displayText = ""
    /// Fired whenever `displayText` changes (or the monitor is toggled).
    var onChange: (() -> Void)?

    private struct CPUTicks {
        var user: UInt64
        var system: UInt64
        var nice: UInt64
        var idle: UInt64
        var total: UInt64 { user + system + nice + idle }
    }

    private struct NetworkSample {
        var received: UInt64
        var sent: UInt64
        var timestamp: TimeInterval
    }

    private var task: Task<Void, Never>?
    private var previousCPU: CPUTicks?
    private var previousNetwork: NetworkSample?
    private var cachedCPUPercent: Double = 0
    private var cachedMemoryPercent: Double = 0
    private var cachedDownSpeed: Double = 0
    private var cachedUpSpeed: Double = 0

    private init() {}

    /// Re-reads the preferences and starts / stops the 1 s tick.
    func reload() {
        stop()
        previousCPU = nil
        previousNetwork = nil
        cachedCPUPercent = 0
        cachedMemoryPercent = 0
        cachedDownSpeed = 0
        cachedUpSpeed = 0

        let enabled = SystemMonitorPreferences.isEnabled
        let showCPU = SystemMonitorPreferences.showCPU
        let showMemory = SystemMonitorPreferences.showMemory
        let showNetwork = SystemMonitorPreferences.showNetwork
        guard enabled, showCPU || showMemory || showNetwork else {
            displayText = ""
            onChange?()
            return
        }

        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.tick(showCPU: showCPU, showMemory: showMemory, showNetwork: showNetwork)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func stop() {
        task?.cancel()
        task = nil
    }

    private func tick(showCPU: Bool, showMemory: Bool, showNetwork: Bool) {
        if showCPU, let usage = sampleCPU() {
            cachedCPUPercent = usage
        }
        if showMemory, let usage = sampleMemory() {
            cachedMemoryPercent = usage
        }
        if showNetwork {
            let speed = sampleNetwork()
            cachedDownSpeed = speed.down
            cachedUpSpeed = speed.up
        }

        var parts: [String] = []
        if showCPU {
            parts.append(String(format: "CPU %.0f%%", cachedCPUPercent))
        }
        if showMemory {
            parts.append(String(format: "内存 %.0f%%", cachedMemoryPercent))
        }
        if showNetwork {
            parts.append("↓\(Self.formatSpeed(cachedDownSpeed)) ↑\(Self.formatSpeed(cachedUpSpeed))")
        }
        let text = parts.joined(separator: "  ")
        guard text != displayText else { return }
        displayText = text
        onChange?()
    }

    // MARK: - CPU

    private func sampleCPU() -> Double? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let result = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                         &cpuCount, &info, &infoCount)
        guard result == KERN_SUCCESS, let info else { return nil }
        defer {
            let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        let stride = Int(CPU_STATE_MAX)
        var user: UInt64 = 0
        var system: UInt64 = 0
        var nice: UInt64 = 0
        var idle: UInt64 = 0
        for index in 0..<Int(cpuCount) {
            let base = index * stride
            user += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            system += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            nice += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            idle += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
        }

        let current = CPUTicks(user: user, system: system, nice: nice, idle: idle)
        guard let previous = previousCPU else {
            previousCPU = current
            return nil
        }
        previousCPU = current
        let totalDelta = current.total >= previous.total ? current.total - previous.total : 0
        let idleDelta = current.idle >= previous.idle ? current.idle - previous.idle : 0
        guard totalDelta > 0 else { return cachedCPUPercent }
        let busy = totalDelta > idleDelta ? totalDelta - idleDelta : 0
        return Double(busy) / Double(totalDelta) * 100
    }

    // MARK: - Memory

    private func sampleMemory() -> Double? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let page = UInt64(pageSize)
        let active = UInt64(stats.active_count) * page
        let wired = UInt64(stats.wire_count) * page
        let compressed = UInt64(stats.compressor_page_count) * page
        let used = active + wired + compressed
        let total = ProcessInfo.processInfo.physicalMemory
        guard total > 0 else { return nil }
        return min(max(Double(used) / Double(total) * 100, 0), 100)
    }

    // MARK: - Network

    private func sampleNetwork() -> (down: Double, up: Double) {
        var received: UInt64 = 0
        var sent: UInt64 = 0
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return (0, 0) }
        defer { freeifaddrs(interfaces) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_LINK),
                  let data = current.pointee.ifa_data else { continue }
            let networkData = data.assumingMemoryBound(to: if_data.self).pointee
            received += UInt64(networkData.ifi_ibytes)
            sent += UInt64(networkData.ifi_obytes)
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard let previous = previousNetwork else {
            previousNetwork = NetworkSample(received: received, sent: sent, timestamp: now)
            return (0, 0)
        }
        previousNetwork = NetworkSample(received: received, sent: sent, timestamp: now)
        let elapsed = max(now - previous.timestamp, 0.001)
        let downBytes = received >= previous.received ? received - previous.received : 0
        let upBytes = sent >= previous.sent ? sent - previous.sent : 0
        return (Double(downBytes) / elapsed, Double(upBytes) / elapsed)
    }

    private static func formatSpeed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 1024 {
            return "\(Int(bytesPerSecond))B/s"
        }
        if bytesPerSecond < 1024 * 1024 {
            return String(format: "%.0fKB/s", bytesPerSecond / 1024)
        }
        if bytesPerSecond < 1024 * 1024 * 1024 {
            return String(format: "%.1fMB/s", bytesPerSecond / (1024 * 1024))
        }
        return String(format: "%.2fGB/s", bytesPerSecond / (1024 * 1024 * 1024))
    }
}
