//
//  NetWatchProbe.swift
//  jj-type
//
//  Blocking probes and actions for the network watchdog. Everything here is
//  `nonisolated` on purpose: the service runs these on a detached task so the
//  main thread never waits on ping/curl/networksetup.
//
//  Two rules learned from the real machine:
//  1. A full-tunnel VPN owns the default route, so "is the physical network
//     up?" must be answered by binding to the physical interface, never by a
//     plain `ping 1.1.1.1`.
//  2. `ping <vpn-internal-host>` is useless: the VPN server may drop ICMP.
//     VPN state comes from `scutil --nc status` (with a utun fallback).
//

import CoreWLAN
import Foundation

nonisolated struct CommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var succeeded: Bool { exitCode == 0 }
    var trimmedOut: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The three-layer connectivity verdict.
///
/// Modelled as a progression instead of a single boolean because the right
/// action differs per layer, and the old "is the VPN service connected?" check
/// could not tell them apart:
///
///   .noLink       — 物理链路都不通 (no interface, or gateway unreachable).
///                   不要先打 API；直接走「备用网络 + OpenVPN」。
///   .localOnly    — 国内通、国外不通。出国的那条路断了。
///                   在备用 Wi-Fi 上 = 隧道掉了 → 直接重启 OpenVPN（关掉再打开），
///                   不要切网络；在坚守 Wi-Fi 上 = 这个网络本身不能用了（坚守不跑
///                   OpenVPN）→ 当成断网走备用网络链路，见 `handleGuardOverseasBlock`。
///   .overseasOK   — 国外链接真的能访问。这才是「VPN 通了」的实证。
///
/// `overseasOK` is deliberately based on a real HTTPS request rather than
/// `scutil`: a VPN may be provided by another client, or the network itself may
/// already be a VPN, in which case no system VPN service exists at all.
nonisolated enum Connectivity: Equatable {
    case noLink(reason: String)
    case localOnly(domestic: String, overseas: String)
    case overseasOK(detail: String)
    /// The link works but everything is behind a login page (hotel / airport /
    /// office Wi-Fi). None of the automatic actions can fix this and switching
    /// the backup network would be pointless, so it is its own verdict — and it
    /// is NOT `.overseasOK`, so a hijacked link never looks healthy.
    case captivePortal(host: String)

    var overseasReachable: Bool {
        if case .overseasOK = self { return true }
        return false
    }

    /// True when the machine has any USABLE internet.
    ///
    /// `.captivePortal` counts as no: requests leave the machine but nothing
    /// real comes back, so a backup Wi-Fi that only reaches a login page must
    /// not be reported as a successful switch.
    var hasInternet: Bool {
        switch self {
        case .noLink, .captivePortal: return false
        case .localOnly, .overseasOK: return true
        }
    }

    /// The portal host when this verdict came from a login page.
    var captiveHost: String? {
        if case .captivePortal(let host) = self { return host }
        return nil
    }

    var detail: String {
        switch self {
        case .noLink(let reason): return "no link: \(reason)"
        case .localOnly(let domestic, let overseas):
            return "domestic ok (\(domestic)), overseas failed (\(overseas))"
        case .overseasOK(let detail): return "overseas ok (http \(detail))"
        case .captivePortal(let host):
            return "captive portal (\(host)) — 需要网页登录"
        }
    }
}

/// Last known "which network is this machine on" label, shown as one line in
/// every webhook message.
///
/// Refreshed by `probeConnectivity` (always off the main actor, it spawns
/// `networksetup` processes) and only READ when a message is rendered — the
/// rendering itself may happen on the main actor and must stay instant.
nonisolated enum NetWatchNetworkLabel {
    static let unknownPlaceholder = "未知"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var value = unknownPlaceholder

    /// True once a probe (or a test send) has resolved the label.
    static var isResolved: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value != unknownPlaceholder
    }

    static var cached: String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    static func commit(_ newValue: String) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

nonisolated enum NetWatchProbe {
    /// Serializes `CWWiFiClient` queries — the probe runs on a detached task
    /// while the settings page can query from its own.
    private static let wifiClientLock = NSLock()

    // MARK: - Command runner

    /// Runs a command with a hard timeout. Output is small for every command
    /// used here, so reading the pipes after termination cannot deadlock.
    ///
    /// `input` feeds stdin (used by the interactive `scutil` session). The
    /// payload is written and closed BEFORE the process starts, so the child
    /// reads EOF-terminated data and a fast exit can never raise SIGPIPE.
    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 10, input: String? = nil) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        if let input {
            let inPipe = Pipe()
            inPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inPipe.fileHandleForWriting.close()
            process.standardInput = inPipe
        }

        let semaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in semaphore.signal() }

        do {
            try process.run()
        } catch {
            return CommandResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            // SIGTERM is only a request: `networksetup` can ignore it while it
            // waits on the system configuration daemon. Without the SIGKILL
            // escalation this function — and the detached probe task around it —
            // would block forever on `readDataToEndOfFile()` below, leaving
            // `isChecking == true` and freezing the watchdog for the rest of the
            // session with no log line at all.
            if semaphore.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = semaphore.wait(timeout: .now() + 2)
            }
        }

        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return CommandResult(exitCode: process.terminationStatus, stdout: out, stderr: err)
    }

    // MARK: - HTTP verdict

    /// The HTTP layer of one probe, kept separate from the transport so the
    /// reachability rule lives in ONE place.
    ///
    /// A bare exit code is not enough: `curl -w %{http_code}` reports `000` on
    /// a transport failure, and a captive portal answers a perfectly fine `200`
    /// with a login page. Both are "the HTTP layer said something", but only the
    /// first means the link is down.
    nonisolated struct HTTPOutcome {
        let code: Int
        let redirectURL: String
        let exitCode: Int32
        let stderr: String

        /// True when an HTTP response actually came back (any status).
        var answered: Bool { code > 0 }

        var summary: String {
            guard answered else {
                let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return "exit \(exitCode)\(err.isEmpty ? "" : " \(err)")"
            }
            // A redirect into a loopback address is a local proxy / hijack
            // marker (ip.cn answers `302 → http://127.0.0.1/`), worth showing.
            if (300..<400).contains(code), !redirectURL.isEmpty {
                return "\(code) -> \(redirectURL)"
            }
            return "\(code)"
        }
    }

    /// The reachability rule used by every probe.
    ///
    /// 2xx/3xx = the path works: 200 is a normal answer, 204/304 are cache /
    /// connectivity-check answers, 301/302 are normal redirects. Anything else
    /// (403 blocked, 5xx gateway down, or no answer at all) is NOT proof that
    /// the road works, so it counts as unreachable.
    ///
    /// Deliberately not "200 only": `ip.cn` (still in the fallback list)
    /// redirects to `http://127.0.0.1/` and never returns 200, and a captive
    /// portal answers 200 while sending you to a login page — "200 only" would
    /// both false-alarm and false-clear.
    static func isReachable(_ outcome: HTTPOutcome) -> Bool {
        (200..<400).contains(outcome.code)
    }

    // MARK: - Interfaces

    /// Wi-Fi interface from `networksetup -listallhardwareports` (usually en0).
    static func detectWiFiInterface() -> String {
        let result = run("/usr/sbin/networksetup", ["-listallhardwareports"])
        var expectingDevice = false
        for line in result.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Hardware Port:") {
                expectingDevice = trimmed.contains("Wi-Fi") || trimmed.contains("AirPort")
            } else if expectingDevice, trimmed.hasPrefix("Device:") {
                let device = trimmed.replacingOccurrences(of: "Device:", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if !device.isEmpty { return device }
            }
        }
        return "en0"
    }

    /// Every `en*` interface that currently has an IPv4 address.
    ///
    /// `ipconfig getifaddr` is NOT enough on its own: it answers from the
    /// DHCP lease cache, so an unplugged Ethernet adapter can keep reporting
    /// an address for a while. That is exactly the failure seen with a USB
    /// adapter — the cable was pulled, but the probe still believed `en7` was
    /// alive (gateway ping then timed out and the watchdog never escalated
    /// because the interface list was never empty). `ifconfig <if>` marks a
    /// dead link, so the interface is also required to be `status: active`.
    static func activeInterfaces() -> [String] {
        let list = run("/sbin/ifconfig", ["-l"]).trimmedOut
        var result: [String] = []
        for name in list.split(separator: " ").map(String.init) where name.hasPrefix("en") {
            // Link state FIRST: it is one cheap command, while `ipconfig
            // getifaddr` must not be asked for an interface that is already
            // known to be down. A Mac usually carries several inactive `en*`
            // adapters (en0..en7 on a laptop with Ethernet), and both commands
            // were spawned for every one of them on every 30 s tick.
            guard linkIsActive(name) else { continue }
            let address = run("/usr/sbin/ipconfig", ["getifaddr", name]).trimmedOut
            guard !address.isEmpty else { continue }
            result.append(name)
        }
        return result
    }

    /// True when the interface reports `status: active`. Interfaces that do not
    /// report a status line at all are treated as active so this check can only
    /// ever remove interfaces that are definitely down.
    static func linkIsActive(_ interface: String) -> Bool {
        let result = run("/sbin/ifconfig", [interface])
        guard result.succeeded else { return false }
        for line in result.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("status:") {
                return trimmed.contains("active")
            }
        }
        return true
    }

    static func gateway(for interface: String) -> String? {
        let value = run("/usr/sbin/ipconfig", ["getoption", interface, "router"]).trimmedOut
        return value.isEmpty ? nil : value
    }

    /// The single entry point the watchdog uses.
    ///
    /// Order matters and is deliberate — it is cheaper and more truthful to
    /// ask from the bottom up:
    ///
    ///   1. Is there a physical link at all? (interface + gateway ping)
    ///      No → `.noLink`. Never fire an HTTP request on a dead link.
    ///   2. Can we reach the overseas URL? → `.overseasOK`. Nothing to fix.
    ///   3. Only then, is the domestic internet alive?
    ///      Yes → `.localOnly` (the route abroad is broken → restart OpenVPN)
    ///      No  → `.noLink`   (everything is down → switch network first)
    ///
    /// Asking overseas AFTER the link check also prevents a 5-8 s hang on every
    /// tick when the cable is unplugged.
    static func probeConnectivity(overseasURL: String, domesticURL: String) -> Connectivity {
        // Layer 1: physical link. A full-tunnel VPN owns the default route, so
        // the gateway ping is bound to the interface.
        let interfaces = activeInterfaces()
        if interfaces.isEmpty {
            NetWatchNetworkLabel.commit("无连接")
            return .noLink(reason: "no active interface")
        }
        var linkDetail = "no reachable interface"
        var linkedInterface: String?
        for interface in interfaces {
            guard let gateway = gateway(for: interface) else { continue }
            let ping = run("/sbin/ping", ["-c", "1", "-t", "2", "-b", interface, gateway], timeout: 5)
            if ping.succeeded {
                linkedInterface = interface
                linkDetail = "\(interface): gateway \(gateway) ok"
                break
            }
            linkDetail = "\(interface): gateway \(gateway) unreachable"
        }
        // Some routers / APs drop ICMP towards the gateway (client isolation,
        // ICMP filtering), so "ping failed" alone must not be reported as a
        // dead link — that would switch the user's Wi-Fi for no reason.
        // Confirm with a DOMESTIC request bound to the interface.
        if linkedInterface == nil {
            for interface in interfaces where domesticProbe(url: domesticURL, interface: interface).reachable {
                linkedInterface = interface
                linkDetail = "\(interface): gateway ping blocked, domestic reachable"
                break
            }
        }
        guard let interface = linkedInterface else {
            NetWatchNetworkLabel.commit("无连接")
            return .noLink(reason: linkDetail)
        }
        // Cached for the webhook text: rendering a message may happen on the
        // main actor, and this lookup spawns `networksetup` / `scutil`
        // processes. The label names the PRIMARY interface, not `interface`
        // (the first one whose gateway answered): with Ethernet and Wi-Fi both
        // connected those are often different devices.
        NetWatchNetworkLabel.commit(currentNetworkLabel())

        // Layer 2: the real question — can we actually open an overseas site?
        // Deliberately NOT bound to the interface: this one has to go through
        // the tunnel to prove that the road abroad works.
        let overseas = httpProbe(url: overseasURL)
        if overseas.reachable {
            return .overseasOK(detail: overseas.summary)
        }

        // Layer 3: is the domestic internet alive? This is what separates
        // "只有出国的路断了" from "整个网络都不通".
        //
        // BOUND to the physical interface: with a full-tunnel VPN the default
        // route belongs to utun, and a HALF-OPEN tunnel swallows the request
        // too. Unbound, that case read "domestic unreachable" and was reported
        // as `.noLink` → the watchdog switched Wi-Fi although the physical
        // link was fine (netwatch.log: `no link: en0: gateway … ok; domestic
        // unreachable (exit 28)`). Bound, the same case is correctly
        // `.localOnly` → restart the VPN.
        //
        // The configured domestic URL is not trusted on its own: a single
        // endpoint being down (maintenance, DNS hiccup) must not be reported as
        // a whole-network outage — a short fallback list decides.
        let domestic = domesticProbe(url: domesticURL, interface: interface)
        if domestic.reachable {
            // Local link works, nothing abroad does. Before blaming the VPN,
            // rule out a login page: a captive portal answers its own hijacked
            // requests, so it looks exactly like "domestic ok, abroad blocked".
            // Neither restarting the VPN nor switching Wi-Fi could fix that, and
            // `.localOnly` would nag about the tunnel on every tick.
            //
            // This step deliberately writes NO log line of its own: it runs on
            // every degraded tick, and the line it used to write flooded a real
            // log with ~200 identical entries that then rotated away the actual
            // incident. The verdict it produces is logged by the tick (throttled).
            if let portal = captivePortalHost(interface: interface) {
                return .captivePortal(host: portal)
            }
            return .localOnly(domestic: domestic.summary, overseas: overseas.summary)
        }
        return .noLink(reason: "\(linkDetail); domestic unreachable (\(domestic.summary))")
    }

    /// Domestic connectivity, tried through the configured URL first and then
    /// through the fallback list. Every attempt is bound to `interface` so the
    /// verdict describes the PHYSICAL link, never the tunnel.
    private static func domesticProbe(url: String,
                                      interface: String) -> (reachable: Bool, summary: String) {
        let result = httpProbe(url: url, interface: interface)
        if result.reachable { return result }
        for fallback in domesticFallbackURLs where fallback != url {
            let retry = httpProbe(url: fallback, interface: interface)
            if retry.reachable { return retry }
        }
        return result
    }

    /// Is the physical link up AND does the domestic internet answer THROUGH IT?
    ///
    /// The gate in front of every OpenVPN launch (see `launchVPN`). Three rules
    /// from the real machine:
    /// 1. 「打开 OpenVPN 时网络必须已经连上」 — launching into a link that is
    ///    still associating / waiting for DHCP makes the client fail its own
    ///    connect, and the watchdog then reports 「VPN 连不上」 for what is really
    ///    「网络还没连好」.
    /// 2. 「国内都没通就不要打开 OpenVPN」 — without a domestic link there is
    ///    nothing for the tunnel to ride on, so a launch only burns the wait.
    /// 3. The domestic probe is BOUND to the interface, so a half-open tunnel
    ///    (the case that triggers most restarts) cannot fake this verdict — its
    ///    default route swallows unbound requests.
    ///
    /// Waiting is part of the contract: a fresh association routinely needs a
    /// few seconds for the lease, and a single probe would call that "down".
    static func linkReady(domesticURL: String, waitSeconds: Int = 20) -> (ready: Bool, detail: String) {
        let deadline = Date().addingTimeInterval(TimeInterval(max(waitSeconds, 0)))
        var detail = "no active interface"
        var triedAny = false
        while true {
            // ONLY the adapter that carries the default route may answer this:
            // the tunnel rides THAT link, so an idle adapter (a cable plugged in
            // next to a working Wi-Fi, or the other way round) must not approve a
            // launch the routed link cannot support.
            let candidates = primaryNetworkInterface().map { [$0] } ?? activeInterfaces()
            for interface in candidates {
                // Checked between interfaces and between rounds: a dead link can
                // cost several curl timeouts per interface, and the caller is
                // waiting on a VPN restart that has its own budget.
                if triedAny, Date() >= deadline { return (false, detail) }
                triedAny = true
                var linkText = "no gateway"
                if let gateway = gateway(for: interface) {
                    let ping = run("/sbin/ping", ["-c", "1", "-t", "2", "-b", interface, gateway], timeout: 5)
                    // ICMP is commonly filtered (client isolation) — the bound
                    // domestic request below is the real proof either way, so a
                    // failed ping is reported but not treated as "link down".
                    linkText = ping.succeeded
                        ? "gateway \(gateway) ok"
                        : "gateway \(gateway) ping blocked"
                }
                let domestic = domesticProbe(url: domesticURL, interface: interface)
                if domestic.reachable {
                    return (true, "\(interface): \(linkText), domestic \(domestic.summary)")
                }
                detail = "\(interface): \(linkText), domestic unreachable (\(domestic.summary))"
            }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 2)
        }
        return (false, detail)
    }

    /// Endpoints tried when the configured domestic URL does not answer. Kept
    /// small and independent of any single provider.
    private static let domesticFallbackURLs = [
        "https://www.baidu.com/img/flexible/logo/pc/result.png",
        "http://captive.apple.com/hotspot-detect.html",
        "https://ip.cn/",
        "http://connect.rom.miui.com/generate_204",
    ]

    /// Raw HTTP result for one URL (status + exit code + redirect target).
    ///
    /// `--max-redirs 0` so the FIRST status is what gets judged: a redirect is
    /// a perfectly good answer, and following it would hang on destinations
    /// like `http://127.0.0.1/`. NO `interface` binding by default — the
    /// overseas probe has to go through the tunnel.
    static func httpOutcome(url urlString: String) -> HTTPOutcome {
        let curl = run("/usr/bin/curl",
                       ["-s", "-o", "/dev/null",
                        "-w", "%{http_code} %{redirect_url}",
                        "--max-redirs", "0", "--max-time", "8", urlString],
                       timeout: 11)
        let parts = curl.trimmedOut.split(separator: " ", maxSplits: 1,
                                          omittingEmptySubsequences: false)
        let code = parts.first.flatMap { Int($0) } ?? 0
        let redirect = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        return HTTPOutcome(code: code,
                           redirectURL: redirect,
                           exitCode: curl.exitCode,
                           stderr: curl.stderr)
    }

    /// Reachability for one URL, judged by `isReachable` (2xx/3xx).
    ///
    /// `interface` binds the request to that network device (`curl --interface`,
    /// which uses `IP_BOUND_IF` on macOS), i.e. the packet leaves through the
    /// physical link and never through a utun tunnel.
    static func httpProbe(url urlString: String,
                          interface: String? = nil) -> (reachable: Bool, summary: String) {
        var arguments = ["-s", "-o", "/dev/null",
                         "-w", "%{http_code} %{redirect_url}",
                         "--max-redirs", "0", "--max-time", "8"]
        if let interface, !interface.isEmpty {
            arguments.append(contentsOf: ["--interface", interface])
        }
        arguments.append(urlString)
        let curl = run("/usr/bin/curl", arguments, timeout: 11)
        let parts = curl.trimmedOut.split(separator: " ", maxSplits: 1,
                                          omittingEmptySubsequences: false)
        let code = parts.first.flatMap { Int($0) } ?? 0
        let redirect = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        let outcome = HTTPOutcome(code: code,
                                  redirectURL: redirect,
                                  exitCode: curl.exitCode,
                                  stderr: curl.stderr)
        return (isReachable(outcome), outcome.summary)
    }

    /// Result of checking one interface for both domestic and overseas reachability.
    struct InterfaceReachability {
        let domestic: Bool
        let overseas: Bool
        let detail: String

        var ok: Bool { domestic && overseas }
    }

    /// Tests domestic + overseas reachability for a specific physical interface.
    ///
    /// `bindOverseas` controls whether the overseas request is pinned to the
    /// interface as well. The guard-Wi-Fi test binds BOTH requests: the guard
    /// network must reach the outside world by itself, without a VPN tunnel.
    /// The wired pre-check leaves the overseas request UNBOUND (the current
    /// default path, which may be the VPN) while domestic is bound to the wired
    /// interface so an unplugged / dead cable still fails.
    static func testInterface(interface: String,
                              overseasURL: String,
                              domesticURL: String,
                              bindOverseas: Bool,
                              attempts: Int = 1) -> InterfaceReachability {
        var domesticOK = false
        var overseasOK = false
        var detail = ""
        let tries = max(attempts, 1)
        for attempt in 0..<tries {
            let domestic = httpProbe(url: domesticURL, interface: interface)
            let overseas = httpProbe(url: overseasURL, interface: bindOverseas ? interface : nil)
            domesticOK = domestic.reachable
            overseasOK = overseas.reachable
            detail = "\(interface): domestic \(domestic.summary), overseas \(overseas.summary)"
            if domesticOK && overseasOK { break }
            if attempt < tries - 1 { Thread.sleep(forTimeInterval: 2) }
        }
        return InterfaceReachability(domestic: domesticOK, overseas: overseasOK, detail: detail)
    }

    /// Domestic + overseas reachability along the CURRENT default route (used
    /// after returning to the guard Wi-Fi: e.g. when wired is still the primary
    /// route, this proves quitting OpenVPN did not leave the machine without
    /// overseas access).
    static func currentPathReachable(overseasURL: String, domesticURL: String) -> InterfaceReachability {
        let domestic = httpProbe(url: domesticURL)
        let overseas = httpProbe(url: overseasURL)
        return InterfaceReachability(
            domestic: domestic.reachable,
            overseas: overseas.reachable,
            detail: "current path: domestic \(domestic.summary), overseas \(overseas.summary)")
    }

    /// Status code + redirect target + body for the captive-portal probe, so
    /// "200 + Success" can be told apart from "200 + login page" — and the
    /// redirect target is captured in the SAME request (asking again would
    /// double the probe cost on every degraded tick).
    private static func httpBody(url urlString: String,
                                 interface: String?) -> (code: Int, redirect: String, body: String) {
        var arguments = ["-s", "-w", "\n%{http_code} %{redirect_url}",
                         "--max-redirs", "0", "--max-time", "5"]
        if let interface, !interface.isEmpty {
            arguments.append(contentsOf: ["--interface", interface])
        }
        arguments.append(urlString)
        let curl = run("/usr/bin/curl", arguments, timeout: 8)
        let lines = curl.stdout.components(separatedBy: "\n")
        let tail = (lines.last ?? "").split(separator: " ", maxSplits: 1,
                                            omittingEmptySubsequences: false)
        let code = tail.first.flatMap { Int($0) } ?? 0
        let redirect = tail.count > 1 ? String(tail[1]).trimmingCharacters(in: .whitespaces) : ""
        return (code, redirect, lines.dropLast().joined(separator: "\n"))
    }

    /// Captive-portal fingerprint. `nil` = no portal detected (or the probe
    /// could not run), otherwise the host the login page points at.
    ///
    /// Only Apple's own endpoint is used: it answers `Success` on a healthy
    /// network, while a hotel / airport portal intercepts it with a redirect or
    /// a login page — both of which plain status-code probing calls healthy.
    ///
    /// BOUND to the physical interface: a portal intercepts the LINK, and an
    /// unbound request would disappear into a dead tunnel instead of reaching
    /// the login page.
    static func captivePortalHost(interface: String) -> String? {
        let result = httpBody(url: captivePortalURL, interface: interface)
        guard result.code > 0 else { return nil }
        if (300..<400).contains(result.code) {
            // The redirect itself is the portal: report its host.
            return URL(string: result.redirect)?.host ?? result.redirect
        }
        if result.body.contains("Success") { return nil }
        // A captive portal rewrites the body; an unrelated 5xx/maintenance page
        // on Apple's host is not something to alert about.
        guard (200..<300).contains(result.code) else { return nil }
        return URL(string: captivePortalURL)?.host ?? captivePortalURL
    }

    private static let captivePortalURL = "http://captive.apple.com/hotspot-detect.html"

    // MARK: - VPN probe

    static func utunHasAddress() -> Bool {
        let result = run("/sbin/ifconfig", [])
        var current = ""
        for line in result.stdout.components(separatedBy: .newlines) {
            if !line.hasPrefix("\t") && !line.hasPrefix(" ") {
                current = line.components(separatedBy: ":").first ?? ""
            } else if current.hasPrefix("utun"), line.contains("inet ") {
                return true
            }
        }
        return false
    }

    // MARK: - Wi-Fi actions

    /// Current SSID, or nil when not associated / not readable.
    ///
    /// CoreWLAN is asked first: it is the documented API and answers as soon
    /// as the app holds the Location grant. `networksetup` is only the
    /// fallback — since macOS 14.4 the system redacts SSIDs for processes
    /// without that grant and it answers "You are not associated with an
    /// AirPort network" on a perfectly connected radio, which used to read as
    /// "no Wi-Fi".
    static func currentWiFiSSID(interface: String) -> String? {
        // Serialized: the 30 s probe tick and the settings-page check button
        // can reach this at the same time from different threads.
        wifiClientLock.lock()
        let wlanSSID = CWWiFiClient.shared().interface(withName: interface)?.ssid()
        wifiClientLock.unlock()
        if let wlanSSID, !wlanSSID.isEmpty {
            return wlanSSID
        }
        let result = run("/usr/sbin/networksetup", ["-getairportnetwork", interface])
        let text = result.trimmedOut
        guard let range = text.range(of: "Current Wi-Fi Network:") else { return nil }
        let ssid = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return ssid.isEmpty ? nil : ssid
    }

    // MARK: - Current network name

    /// Label for the webhook「网络」line: names the interface the system is
    /// actually routing through.
    ///
    /// A Mac can be online over BOTH Ethernet and Wi-Fi at once, so "which
    /// network am I on" is answered by `scutil`'s PrimaryInterface (service
    /// order + reachable router), never by whichever `en*` shows up first.
    static func currentNetworkLabel() -> String {
        networkLabel(interface: primaryNetworkInterface())
    }

    /// The interface the default route really uses.
    ///
    /// `scutil show State:/Network/Global/IPv4` is the same source System
    /// Settings → Network marks as active. With a system VPN the primary
    /// becomes `utun*`, which is not a physical network — then the first
    /// ENABLED service in `networksetup -listnetworkserviceorder` order that
    /// has a live address wins (service order is the system's priority).
    static func primaryNetworkInterface() -> String? {
        let state = run("/usr/sbin/scutil", [], timeout: 5,
                        input: "show State:/Network/Global/IPv4\n").stdout
        for line in state.components(separatedBy: .newlines) {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2, parts[0] == "PrimaryInterface", parts[1].hasPrefix("en") {
                return parts[1]
            }
        }
        for service in networkServices()
        where !service.disabled && service.device.hasPrefix("en") {
            guard linkIsActive(service.device) else { continue }
            let address = run("/usr/sbin/ipconfig", ["getifaddr", service.device]).trimmedOut
            if !address.isEmpty { return service.device }
        }
        return activeInterfaces().first
    }

    /// Human-readable name of the network behind `interface`, for webhook
    /// text: the Wi-Fi SSID, or for a wired link the macOS network-service name
    /// ("USB 10/100/1000 LAN" — what System Settings → Network shows, the
    /// closest thing a wired connection has to a network name).
    static func networkLabel(interface: String?) -> String {
        guard let interface else { return "无连接" }
        if let ssid = currentWiFiSSID(interface: interface), !ssid.isEmpty {
            return "Wi-Fi「\(ssid)」"
        }
        if let service = networkServiceName(forInterface: interface), !service.isEmpty {
            return "\(service)（\(interface)）"
        }
        return interface
    }

    /// One entry of `networksetup -listnetworkserviceorder`, in service order.
    struct NetworkService {
        let name: String
        let device: String
        let disabled: Bool
    }

    /// Parses `networksetup -listnetworkserviceorder`:
    ///
    ///     (1) Wi-Fi
    ///     (Hardware Port: Wi-Fi, Device: en0)
    ///
    /// A disabled service is prefixed with `* (1) …`. Only numbered lines start
    /// a service; `(Hardware Port: …)` lines must not be mistaken for one
    /// (both start with "(").
    static func networkServices() -> [NetworkService] {
        let result = run("/usr/sbin/networksetup", ["-listnetworkserviceorder"])
        var services: [NetworkService] = []
        var pendingName: String?
        var pendingDisabled = false
        for line in result.stdout.components(separatedBy: .newlines) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            var disabled = false
            if trimmed.hasPrefix("*") {
                disabled = true
                trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if trimmed.hasPrefix("("), trimmed.count > 2,
               let close = trimmed.firstIndex(of: ")"),
               trimmed[trimmed.index(after: trimmed.startIndex)].isNumber {
                let name = trimmed[trimmed.index(after: close)...].trimmingCharacters(in: .whitespaces)
                pendingName = name.isEmpty ? nil : name
                pendingDisabled = disabled
                continue
            }
            if let name = pendingName, let deviceRange = trimmed.range(of: "Device:") {
                // Exact device match: "Device: en1" must not swallow "en10".
                let device = trimmed[deviceRange.upperBound...]
                    .trimmingCharacters(in: CharacterSet(charactersIn: ") ").union(.whitespaces))
                services.append(NetworkService(name: name, device: device, disabled: pendingDisabled))
                pendingName = nil
            }
        }
        return services
    }

    /// Service name for a device, e.g. "USB 10/100/1000 LAN".
    static func networkServiceName(forInterface interface: String) -> String? {
        networkServices().first { $0.device == interface }?.name
    }

    /// Enables or disables a network service by its networksetup NAME (not the
    /// device). Requires admin privileges: an admin user in an interactive
    /// session succeeds without escalation, a standard user fails and the
    /// failure is reported in `error`.
    ///
    /// The state is read back afterwards because `networksetup` has the same
    /// habit as `joinWiFi`: it can exit 0 while the change did not actually
    /// stick. A failed read-back only downgrades a success, never upgrades one.
    static func setNetworkServiceEnabled(name: String, on: Bool) -> (ok: Bool, error: String) {
        let state = on ? "on" : "off"
        let result = run("/usr/sbin/networksetup", ["-setnetworkserviceenabled", name, state], timeout: 15)
        guard result.succeeded else {
            let message = result.stderr.isEmpty ? result.stdout : result.stderr
            return (false, message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let verify = run("/usr/sbin/networksetup", ["-getnetworkserviceenabled", name], timeout: 10)
        if verify.succeeded {
            let expected = on ? "Enabled" : "Disabled"
            if !verify.trimmedOut.contains(expected) {
                return (false, "服务状态未生效（\(verify.trimmedOut)）")
            }
        }
        return (true, "")
    }

    static func wifiPowerOn(interface: String) -> Bool {
        run("/usr/sbin/networksetup", ["-setairportpower", interface, "on"]).succeeded
    }

    static func wifiPowerState(interface: String) -> Bool? {
        let text = run("/usr/sbin/networksetup", ["-getairportpower", interface]).trimmedOut
        if text.hasSuffix(": On") { return true }
        if text.hasSuffix(": Off") { return false }
        return nil
    }

    /// Powers Wi-Fi on, waits for the radio to come up, joins the SSID and
    /// waits for the association to appear.
    ///
    /// Two real-world details make this more than a single command:
    /// 1. `-setairportnetwork` runs immediately after `-setairportpower on` is
    ///    silently dropped — the interface is still off, so the join command
    ///    reports success without ever associating. The radio must be polled
    ///    until it reports On first.
    /// 2. `networksetup` can exit 0 even when the join failed, so the SSID is
    ///    verified by polling instead of trusting the exit code.
    /// `keepPoweredOn` leaves the radio on after a failed join.
    ///
    /// A MANUAL switch restores the original power state (the user's machine is
    /// changed back), but an AUTOMATIC outage response must leave the radio ON:
    /// the whole point is to keep trying the backup network, and constantly
    /// power-cycling the radio between retries makes every attempt slower and
    /// less likely to succeed.
    static func joinWiFi(interface: String,
                         ssid: String,
                         password: String,
                         keepPoweredOn: Bool = false) -> Bool {
        // Snapshot the radio state BEFORE touching it.
        let wasOff = (wifiPowerState(interface: interface) == false)
        if joinWiFiAttempt(interface: interface, ssid: ssid, password: password) { return true }
        guard !keepPoweredOn, wasOff else { return false }
        // Restore the user's machine: an idle radio drains battery and
        // re-associates with random networks.
        _ = run("/usr/sbin/networksetup", ["-setairportpower", interface, "off"], timeout: 15)
        NetWatchLog.note("wifi restored to off after failed join")
        return false
    }

    /// The actual join sequence, without the failure cleanup.
    private static func joinWiFiAttempt(interface: String, ssid: String, password: String) -> Bool {
        // `nil` means the power state could not be parsed (localised output /
        // unknown interface). Treat it as "may need powering on" and still wait
        // for a stable On state, instead of joining a radio that is not ready.
        if wifiPowerState(interface: interface) != true {
            _ = wifiPowerOn(interface: interface)
            // Up to ~8 s for the radio to finish powering up.
            var powered = false
            for _ in 0..<16 {
                if wifiPowerState(interface: interface) == true { powered = true; break }
                Thread.sleep(forTimeInterval: 0.5)
            }
            if !powered { return false }
            // Give the driver a moment to scan before asking it to join.
            Thread.sleep(forTimeInterval: 1.5)
        }

        // Already associated with the target: nothing to do (re-joining would
        // briefly drop a perfectly good link).
        if currentWiFiSSID(interface: interface) == ssid { return true }

        _ = run("/usr/sbin/networksetup", ["-setairportnetwork", interface, ssid, password], timeout: 25)
        // Association + DHCP can take a while after a radio cold start.
        for _ in 0..<40 {
            if currentWiFiSSID(interface: interface) == ssid { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    // MARK: - Captive-portal web login

    /// RC4 keystream over `src`, lowercase hex — byte-for-byte what the portal's
    /// own `do_encrypt_rc4` produces for an ASCII password (the JS works on UTF-16
    /// code units, this on UTF-8 bytes, so a non-ASCII password would diverge).
    ///
    /// Sangfor AC does not encrypt the password for security; it only keeps it
    /// out of the URL bar. The key is the same millisecond timestamp sent back
    /// as `auth_tag`, so both halves have to come from one clock read.
    static func rc4Hex(_ src: String, key: String) -> String {
        let password = Array(key.utf8)
        guard !password.isEmpty else { return "" }
        var box = Array(0...255)
        var j = 0
        for i in 0..<256 {
            j = (j + box[i] + Int(password[i % password.count])) % 256
            box.swapAt(i, j)
        }
        var out = ""
        out.reserveCapacity(src.utf8.count * 2)
        var a = 0
        var b = 0
        for byte in src.utf8 {
            a = (a + 1) % 256
            b = (b + box[a]) % 256
            box.swapAt(a, b)
            out += String(format: "%02x", Int(byte) ^ Int(box[(box[a] + box[b]) % 256]))
        }
        return out
    }

    /// Turns the address the user types (the one they open in a browser) into the
    /// login endpoint. A path that already names `login.php` is kept as typed.
    static func portalEndpoint(_ address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let url = URL(string: withScheme) else { return withScheme }
        if url.lastPathComponent == "login.php" { return withScheme }
        return withScheme.hasSuffix("/")
            ? withScheme + "ac_portal/login.php"
            : withScheme + "/ac_portal/login.php"
    }

    struct PortalLoginResult {
        let success: Bool
        /// The portal's own message ("logon success" / 注销失败…), or the curl
        /// failure when the request never got an answer.
        let message: String
    }

    /// Signs in to a Sangfor AC web-auth portal (`/ac_portal/login.php`).
    ///
    /// Verified live against a Sangfor AC deployment (2026-12-28): one cookie-less POST
    /// answers `{"success":true,"msg":"logon success"}` in ~70 ms and the link is
    /// usable immediately — no session cookie, captcha or JS handshake needed.
    /// The portal keys the session to the client IP + MAC, so the request is
    /// BOUND to the Wi-Fi interface: an unbound one may leave through a working
    /// wired default route and authenticate the wrong host.
    static func loginPortal(endpoint: String,
                           user: String,
                           password: String,
                           interface: String?) -> PortalLoginResult {
        let url = portalEndpoint(endpoint)
        guard !url.isEmpty, !user.isEmpty, !password.isEmpty else {
            return PortalLoginResult(success: false, message: "认证地址 / 账号 / 密码不完整")
        }
        let tag = String(Int64(Date().timeIntervalSince1970 * 1000))
        var arguments = ["-s", "--max-time", "10", "-X", "POST",
                         "--data-urlencode", "opr=pwdLogin",
                         "--data-urlencode", "userName=\(user)",
                         "--data-urlencode", "pwd=\(rc4Hex(password, key: tag))",
                         "--data-urlencode", "auth_tag=\(tag)",
                         "--data-urlencode", "rememberPwd=1"]
        if let interface, !interface.isEmpty {
            arguments.append(contentsOf: ["--interface", interface])
        }
        arguments.append(url)
        let result = run("/usr/bin/curl", arguments, timeout: 13)
        let body = result.trimmedOut
        guard !body.isEmpty else {
            return PortalLoginResult(success: false,
                                     message: "无响应（\(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr))")
        }
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let message = (json["msg"] as? String) ?? body
            // `success` is a real boolean in every observed reply; a missing key
            // counts as a failure rather than guessing from the text.
            return PortalLoginResult(success: (json["success"] as? Bool) ?? false, message: message)
        }
        return PortalLoginResult(success: false, message: "响应无法解析：\(body.prefix(120))")
    }

    // MARK: - VPN actions

    static func appExecutablePath(appPath: String) -> String? {
        Bundle(path: appPath)?.executableURL?.path
    }

    static func processRunning(appPath: String) -> Bool {
        run("/usr/bin/pgrep", ["-f", appPath]).succeeded
    }

    /// Which processes belong to the VPN app.
    ///
    /// `pgrep -f <appPath>` only matches the main executable (its argv holds
    /// the bundle path); the privileged helper and the connection workers carry
    /// other argv. They are matched by their executable directory instead, so
    /// a half-dead VPN (helper still holding the tunnel) is also cleared.
    private static func vpnProcessPIDs(appPath: String) -> [String] {
        guard !appPath.isEmpty else { return [] }
        var pids: [String] = []
        // Both forms are needed: the main executable's argv holds the bundle
        // path itself, while its helpers hold "<bundle>/Contents/…".
        for needle in [appPath, appPath + "/"] {
            let result = run("/usr/bin/pgrep", ["-f", needle])
            guard result.succeeded else { continue }
            for raw in result.trimmedOut.components(separatedBy: .newlines) {
                let value = raw.trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty, !pids.contains(value) else { continue }
                // Guard against collateral damage: `pgrep -f` matches the FULL
                // command line, so an editor or a Finder window showing this
                // path would match too. Only real processes of this bundle
                // (executable inside "<app>/Contents/") are killed.
                guard processBelongsToBundle(pid: value, appPath: appPath) else {
                    NetWatchLog.note("skip pid \(value): not part of \(appPath)")
                    continue
                }
                pids.append(value)
            }
        }
        return pids
    }

    /// True when the process's executable lives inside the given bundle.
    ///
    /// The argv is matched as a PREFIX instead of being split on spaces: bundle
    /// paths routinely contain spaces ("OpenVPN Connect.app"), and
    /// `ps -o command=` shows the raw command line, so splitting turned
    /// "/Applications/OpenVPN Connect/…" into "/Applications/OpenVPN" and made
    /// every real VPN process look foreign.
    ///
    /// A PID that `ps` cannot describe is treated as a MATCH: it was listed by
    /// `pgrep` a moment ago, so it is either a process that just exited (killing
    /// it is harmless) or a permission-restricted helper (which must still be
    /// cleared). Refusing to kill those left a dead helper holding the tunnel.
    private static func processBelongsToBundle(pid: String, appPath: String) -> Bool {
        let result = run("/bin/ps", ["-p", pid, "-o", "command="])
        guard result.succeeded else { return true }
        let command = result.trimmedOut
        guard !command.isEmpty else { return true }
        return command.hasPrefix(appPath + "/")
    }

    /// SIGKILLs every process of the VPN app and waits for the tunnel to drop.
    ///
    /// This is the escalation path: `--quit` is asynchronous and silently does
    /// nothing when the GUI is wedged, which leaves the tunnel half-open and
    /// makes every later relaunch look like it "connected" while passing no
    /// traffic. A hard kill guarantees a clean slate.
    @discardableResult
    static func forceKillVPN(appPath: String) -> Bool {
        let pids = vpnProcessPIDs(appPath: appPath)
        NetWatchLog.note("force kill vpn pids=\(pids.joined(separator: ","))")
        guard !pids.isEmpty else { return true }

        _ = run("/bin/kill", ["-9"] + pids, timeout: 10)
        for _ in 0..<20 {
            if !processRunning(appPath: appPath) { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        // The helper may outlive the GUI; kill whatever is left, then wait for
        // the utun interface to disappear.
        let remaining = vpnProcessPIDs(appPath: appPath)
        if !remaining.isEmpty {
            _ = run("/bin/kill", ["-9"] + remaining, timeout: 10)
            Thread.sleep(forTimeInterval: 1)
        }
        for _ in 0..<10 {
            if !utunHasAddress() { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return !processRunning(appPath: appPath)
    }

    /// Launches the VPN app and waits for the road abroad to actually work.
    /// `open -a` requires the FULL bundle path — an app name silently fails.
    ///
    /// Readiness is judged by `verifyURL` (the overseas link), not by a VPN
    /// service name: a VPN may be provided by any client, or the network itself
    /// may be a VPN, in which case no system service exists to query.
    ///
    /// `domesticURL` is the PRE-LAUNCH gate (see `linkReady`): OpenVPN is only
    /// opened once the physical link is up and the domestic internet answers
    /// through it, and it is not opened at all when that never happens. Skipping
    /// the launch is reported as `false` — the caller then treats the network as
    /// unusable (which is exactly what it is) instead of blaming the client.
    static func launchVPN(appPath: String,
                          domesticURL: String,
                          verifyURL: String,
                          waitSeconds: Int) -> Bool {
        guard !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) else {
            NetWatchLog.note("vpn launch failed: bundle missing at \(appPath)")
            return false
        }
        if !domesticURL.isEmpty {
            let link = linkReady(domesticURL: domesticURL)
            guard link.ready else {
                NetWatchLog.note("vpn launch skipped: network not ready (\(link.detail))")
                return false
            }
            NetWatchLog.note("vpn launch gate: network ready (\(link.detail))")
        }
        _ = run("/usr/bin/open", ["-a", appPath], timeout: 15)

        let deadline = Date().addingTimeInterval(TimeInterval(max(waitSeconds, 10)))
        while Date() < deadline {
            if httpProbe(url: verifyURL).reachable { return true }
            Thread.sleep(forTimeInterval: 2)
        }
        return false
    }

    /// Quits the VPN app and waits for it to disappear, escalating to SIGKILL
    /// when the graceful `--quit` hangs / silently no-ops. Returns true when no
    /// VPN process is left running.
    static func quitVPN(appPath: String) -> Bool {
        guard !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) else { return true }
        guard processRunning(appPath: appPath) else { return true }
        if let executable = appExecutablePath(appPath: appPath) {
            _ = run(executable, ["--quit"], timeout: 10)
            for _ in 0..<20 {
                if !processRunning(appPath: appPath) { return true }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        NetWatchLog.note("vpn quit timed out, forcing")
        forceKillVPN(appPath: appPath)
        return !processRunning(appPath: appPath)
    }

    /// Graceful attempt first (`--quit` + relaunch, the fast path that keeps the
    /// GUI session), then — only when that fails — a hard SIGKILL + relaunch.
    ///
    /// `hardFirst` skips the graceful step; it is what the watchdog uses when a
    /// HALF-OPEN tunnel is suspected (domestic internet up, VPN not connected).
    static func restartVPN(appPath: String,
                           domesticURL: String,
                           verifyURL: String,
                           waitSeconds: Int,
                           hardFirst: Bool = false) -> Bool {
        guard !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) else {
            NetWatchLog.note("vpn restart failed: bundle missing at \(appPath)")
            return false
        }

        if hardFirst {
            NetWatchLog.note("vpn restart: hard kill first")
            forceKillVPN(appPath: appPath)
            if launchVPN(appPath: appPath, domesticURL: domesticURL,
                         verifyURL: verifyURL, waitSeconds: waitSeconds) {
                NetWatchLog.note("vpn restart: connected after hard kill")
                return true
            }
            // One more full cycle: a cold-started client occasionally needs a
            // second launch to restore the profile session.
            NetWatchLog.note("vpn restart: retrying full cycle")
            forceKillVPN(appPath: appPath)
            let ok = launchVPN(appPath: appPath, domesticURL: domesticURL,
                               verifyURL: verifyURL, waitSeconds: waitSeconds)
            NetWatchLog.note("vpn restart: \(ok ? "succeeded" : "failed") on retry")
            return ok
        }

        if quitVPN(appPath: appPath),
           launchVPN(appPath: appPath, domesticURL: domesticURL,
                     verifyURL: verifyURL, waitSeconds: waitSeconds) {
            return true
        }

        NetWatchLog.note("vpn restart: graceful path failed, hard kill + relaunch")
        forceKillVPN(appPath: appPath)
        return launchVPN(appPath: appPath, domesticURL: domesticURL,
                         verifyURL: verifyURL, waitSeconds: waitSeconds)
    }

    // MARK: - App launch

    static func launchApp(path: String) -> Bool {
        run("/usr/bin/open", ["-a", path], timeout: 10).succeeded
    }
}
