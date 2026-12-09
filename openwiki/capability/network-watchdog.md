---
type: Capability
title: Network Watchdog (NetWatch)
description: The NetWatch module that detects network outages, automatically switches to backup Wi-Fi, restarts VPN, relaunches apps, and sends webhook notifications — all from the menu bar.
tags: [jjtype, netwatch, networking, vpn, wifi, webhook]
timestamp: "2026-12-07"
---

# Network Watchdog (NetWatch)

Introduced in 1.12.0, NetWatch is a state-machine-driven network watchdog that lives in the menu bar. When the network goes down, it runs a configurable recovery chain: **switch to backup Wi-Fi → wait for connectivity → (optional) restart VPN → (optional) launch an app → webhook notification**.

NetWatch is controlled by `NetWatchService.shared` (`jj-type/NetWatch/NetWatchService.swift`), invoked by `AppDelegate` during startup. The status menu submenu shows the current phase, last check time, and manual-action buttons.

## Source files

All under `jj-type/NetWatch/`:

| File | Responsibility |
|---|---|
| `NetWatchService.swift` | MainActor state machine; one timer drives everything |
| `NetWatchConfig.swift` | Persisted configuration (UserDefaults JSON); Wi-Fi password in Keychain |
| `NetWatchProbe.swift` | `nonisolated` blocking probes (ping, curl, networksetup) |
| `NetWatchWebhook.swift` | Zoho Cliq-compatible webhook sender with offline queue |
| `NetWatchSettingsPage.swift` | Settings page UI — 4 cards in a scroll container |
| `NetWatchLog.swift` | Async-friendly logging via `OSLog` |

## State machine

`NetWatchPhase` drives all decisions:

| Phase | Meaning |
|---|---|
| `.disabled` | Watchdog turned off; no timer runs |
| `.healthy` | All probe targets reachable; periodic heartbeat may fire |
| `.networkDown(since:)` | Outage detected but before outage threshold; timer counts up |
| `.switching` | Actively joining backup Wi-Fi / waiting for link |
| `.recovering` | Network came back after a switch; running VPN restart + app launch chain |
| `.vpnDown(since:)` | VPN tunnel broken but local network works; counts up to threshold |
| `.failed(reason:)` | Recovery chain exhausted or unrecoverable error |

### Core flow

```
timer tick → probe (interface-bound) → connectivity verdict →
  .overseasOK  → reset outage/VPN timers → maybe heartbeat
  .localOnly   → count VPN-down timer → if exceeded → (backup Wi-Fi pre-check →)
                  restart VPN
  .noLink      → count outage timer → if exceeded → switch Wi-Fi →
                  wait → if still down → cooldown →
                  if back → recover (VPN + app + webhook)
```

One `NSTimer` on the main actor fires every `checkInterval` (default 30 s). Blocking work (ping, curl, `networksetup`, `ifconfig`, `scutil`, `pgrep`, `kill`) runs on a detached task; state mutations stay on the main actor.

## Three-layer connectivity

`NetWatchProbe.Connectivity` models three distinct verdicts — the old boolean check could not tell them apart:

| Verdict | Detection | Action |
|---|---|---|
| `.noLink` | No interface with an active link, or gateway ping fails AND the interface-bound domestic probe fails | Switch to backup Wi-Fi immediately |
| `.localOnly(domestic:, overseas:)` | Domestic URL (default `https://www.baidu.com/`) answers but the overseas URL fails, and no captive portal is behind it | If a backup Wi-Fi is configured and the machine is on a DIFFERENT Wi-Fi, join the backup network first, then restart VPN; otherwise restart VPN only |
| `.captivePortal(host:)` | Domestic answers, overseas does not, AND Apple's connectivity page (interface-bound) returns something other than `Success` | Nothing automatic: no VPN restart, no switch, no heartbeat. Shows 「需要网页登录」 until the user signs in, then the recovery notice reports how long the portal blocked the network |
| `.overseasOK(detail:)` | Overseas URL answers 2xx/3xx | Healthy; no action |

**Reachability rule (1.15.0)**: 2xx and 3xx count as reachable; 403 (blocked), 5xx (gateway down), a transport failure or a timeout do not. Not "200 only" — `ip.cn` answers `302 → http://127.0.0.1/` on a healthy network, and `generate_204` endpoints answer 204. `--max-redirs 0` so the FIRST status is judged (following the `127.0.0.1` redirect hangs).

**Default domestic URL caveat**: `https://ip.cn/` used to be the default and is now only a fallback — on a normal Mac network it redirects into `http://127.0.0.1/` (local proxy / hijack shape), which makes it a poor first-choice probe.

**Key design rule**: probes bind to the physical interface (`ping -b en0`, `curl --interface en0`) so a full-tunnel VPN that owns the default route never masks the real link state. The old VPN-status-only (`scutil --nc status`) check was replaced because non-system VPN clients (or networks that are themselves VPNs) would not show up there.

- The **overseas** probe is deliberately UNBOUND — it has to go through the tunnel, that is the proof.
- The **domestic** probe is BOUND to the linked interface (`1.15.0`). Unbound, a HALF-OPEN tunnel (default route installed, no traffic) also killed the domestic request, so the verdict became `.noLink` and the watchdog switched Wi-Fi while the physical link was fine (`netwatch.log`: `no link: en0: gateway … ok; domestic unreachable (exit 28)`). Bound, the same situation is `.localOnly` → restart the VPN.
- A **failed gateway ping** no longer means "no link" on its own: when no interface answers the ping, an interface-bound domestic request decides, because routers and APs routinely filter ICMP to the gateway.
- Child processes run with a hard timeout and escalate `SIGTERM` → `SIGKILL` after 2 s. Without the SIGKILL an unresponsive `networksetup` blocked the pipe read forever, leaving `isChecking == true` and freezing the whole watchdog with no log line.

## VPN restart logic

When `.localOnly` persists past the VPN grace threshold, the watchdog:

0. **Backup-network pre-check (1.20.0)**: if a backup Wi-Fi is configured and the machine is currently associated with a DIFFERENT Wi-Fi, join the backup network first — some networks block the VPN server itself, so a restart there can never connect. A wired connection or no association leaves the network untouched. After the join, the overseas link is probed once: if it already answers, the VPN is NOT restarted (`kind .vpnRestored`, "已切换到备用 Wi-Fi「…」，国外链接已可访问，未重启 VPN"). A failed join is logged and the restart still runs on the current network (old behaviour as the fallback).
1. **Quit**: sends `--quit` to OpenVPN Connect's GUI process with a 15 s timeout; upgrades to `SIGKILL` if the GUI hangs.
2. **Purge**: finds all processes whose executable resides under the VPN app bundle (`<app>/Contents/`), not just matching the bundle name — prevents killing unrelated processes whose command line contains the bundle path.
3. **Relaunch**: opens the full bundle path (not `open -a <name>` which silently fails).
4. **Wait**: polls connectivity until `vpnWaitSeconds` elapses; skips the check tick while waiting.

Failed restarts use **exponential backoff** (2 → 4 → 8 → ... → max 30 min) to avoid hammering the system.

## Heartbeat (1.13.0, hardened in 1.13.1)

Periodic "still running" webhook that fires on the normal probe tick — **no dedicated timer**. `heartbeatClock` measures elapsed time from the last anchor; once it exceeds `heartbeatInterval` (default 7200 s), one heartbeat is sent and the clock advances to now. Failures use a 5-minute retry window only (never enter the offline queue — a stale "still running" message is misleading hours later).

**Anchor rules (1.13.1)** — these exist because the heartbeat used to stall silently:

- **Persisted** to `UserDefaults` (`netWatch.heartbeatClock`). An app restart (kill -9, update reload, quit/relaunch) no longer restarts the count. An anchor older than 2 × interval is discarded on start, because reporting "still running" for a process that was not running is a lie.
- **NEVER re-anchored on recovery** (1.15.0) — the earlier rule re-anchored when any `NetWatchPhase.isOutage` state (which INCLUDES `vpnDown`) returned to healthy, so every brief VPN blip postponed the next heartbeat by a whole interval. A real log showed 09:09 → 12:01 and 15:05 → 20:23 between two heartbeats with a 7200 s interval. The anchor now means "the last heartbeat was actually sent"; the cadence can only drift by one check interval (plus the outage itself, during which no heartbeat can be sent).
- **Re-anchored on wake** (`NSWorkspace.didWakeNotification` → `handleWake()`), which also probes immediately. A sleeping `Timer` coalesces missed fires into one, so a nap crossing the interval used to deliver a single stale heartbeat right after waking — the notorious "one notification at 2 am".
- **Shortened interval** takes effect at once: re-anchor only if the new interval has not already elapsed, so an already-due heartbeat is not postponed.
- Every rejection is logged **once per change** (`heartbeat skipped: <reason>`), so a stalled heartbeat is visible in `netwatch.log`. The old silent `guard` made this undebuggable.

**Outage anchor (1.13.1)**: `outageStart` is also persisted (`netWatch.outageStart`, 24 h stale limit) so a process restart mid-outage does not restart the 断网判定 countdown — the backup-Wi-Fi switch resumes immediately instead of waiting another full threshold. `stop(preservingOutage:)` distinguishes a user disabling the watchdog (clears both anchors) from the process going away (`AppDelegate.applicationWillTerminate` passes `true`, keeping them).

## Recovery notification (1.15.0)

Any degraded period that ends is announced on the very tick that detected the recovery — no waiting for the recovery chain:

| Incident | Notifier | Result line |
|---|---|---|
| link back before `outageThresholdSeconds` | `sendRecoveryNotice()` in `handle()`'s `.overseasOK` branch | 网络已自行恢复，未触发备用网络切换 |
| tunnel reconnected on its own (`vpnDown` → `.overseasOK`, no restart attempted) | same | 国外链接已恢复，VPN 未重启 |
| outage that reached the switch chain | head of `runRecovery()` | 已切换到备用 Wi-Fi「…」，正在检查 VPN |
| outage that ENDED while the app was not running (quit / relaunch / update) | `sendStartupRecoveryNotice()` on the first healthy probe after launch | 网络已恢复（守护启动时探测正常，上次运行在 MM-dd HH:mm 曾检测到断网） |

The last row exists because a process that is not running cannot observe the transition: `restoreOutageStart()` keeps the anchor, `start()` remembers it in `startupOutageNotice`, and the first verdict consumes it — still down resumes the normal outage flow, already up sends the catch-up notice. The anchor is reported as a start TIME, never as a duration, since the app cannot know when the link actually came back.

`runRecovery()` sends its notice **before** the VPN kill/relaunch/wait + app launch, because that chain can take a full minute and used to delay the message until long after the network was usable again. A successful chain then stays silent; only failures produce a follow-up with kind `恢复流程未完成` / `VPN 连接失败`.

`recoveryNoticeMinSeconds` (default 60 s, settings: 恢复通知最小中断) suppresses the chain-less notices for shorter blips — the same log contained ten 15-30 s `localOnly` blips in one hour, and each one would have posted a message. Incidents that were already announced by a switch/VPN-failure message always report their recovery, so the floor is not applied to them.

Both paths use `NetWatchWebhook.deliver`, so a notice that cannot be POSTed (fresh DHCP lease, DNS still down) is queued and flushed on the next healthy tick.

## Offline queue

`NetWatchWebhook` maintains a thread-safe in-memory queue (`NSLock`-guarded, max 50 entries) that persists to `~/Library/Application Support/JJType/NetWatchQueue.json`. Messages accumulate while the network is down and are flushed in order on the next successful probe. Heartbeat messages bypass the queue (use `send` not `deliver`).

## Message format

Every message is a plain-text log entry: `[JJType 网络守护] <kind>` / 时间 / 主机 / **网络** / 原因 / 结果 / 详情, closed by a separator. The 网络 line names the network actually in use: the Wi-Fi SSID (`Wi-Fi「…」`), or for a wired link the macOS network service name (`USB 10/100/1000 LAN（en7）`), falling back to the bare interface; `无连接` when nothing is linked.

"Actually in use" means the system's **primary interface** (`scutil show State:/Network/Global/IPv4` → `PrimaryInterface`), NOT whichever `en*` answered its gateway ping first — with Ethernet and Wi-Fi both connected those are different devices, and the line used to claim Wi-Fi while the machine was really routing over en7. When the primary is a `utun*` (system VPN), the first *enabled* service in `networksetup -listnetworkserviceorder` order with a live address wins. `networkServices()` parses that order once into name + device + disabled.

The label is cached (`NetWatchNetworkLabel`, lock-guarded) and refreshed by `probeConnectivity` on its detached probe task — rendering a message may happen on the main actor and must never spawn `networksetup`. A message that ends up in the offline queue keeps the label it was rendered with, i.e. the network as it was when the incident happened.

## Wi-Fi SSID needs the Location grant

Since macOS 14.4 the system **redacts SSIDs** for processes without Location authorization: `networksetup -getairportnetwork` answers "You are not associated with an AirPort network" on a connected radio, and `system_profiler` shows `<redacted>`. The watchdog therefore reads the SSID through CoreWLAN (`CWWiFiClient.shared().interface(withName:)?.ssid()`, `networksetup` as fallback), and `Info.plist` carries `NSLocationWhenInUseUsageDescription`. `LocationPermission` (CoreLocation wrapper) surfaces the grant:

- automatically requested the first time the 网络守护 settings page is shown (`NetWatchSettingsPage.pageDidShow()` — NOT from `refresh()`, which also runs on every 30 s status tick),
- a status row + button in the 备用 Wi-Fi card covering 未授权 / 已拒绝（跳转系统设置）/ 已授权.

Without the grant the watchdog degrades safely: the webhook shows `Wi-Fi（en0）` instead of a name, the VPN pre-check logs "SSID unreadable" and skips the switch, and `joinWiFi` cannot verify the association. No location data is ever read, stored or transmitted.

## Keychain isolation

Wi-Fi passwords live in a **separate Keychain service** (`com.aigens.jj-type.netwatch`) from AI provider keys (`com.aigens.jj-type.provider`). Each password is stored under its SSID as the account name. If the user changes the SSID in settings, the old password is never silently written under the new name — that would corrupt another network's key.

## Persistence

- **Config**: `NetWatchConfig` persisted as JSON in UserDefaults under `jjtype.netWatch.config`.
- **Wi-Fi password**: Keychain service `com.aigens.jj-type.netwatch`, account = SSID.
- **Webhook queue**: `~/Library/Application Support/JJType/netwatch-queue.json`. The file's ABSENCE means "empty" — an empty queue is never written, so the per-tick `flush` costs one failed read instead of a rewrite.
- **Heartbeat state**: `netWatch.heartbeatClock` (last heartbeat sent) and `netWatch.lastHeartbeatSent` (shown as 「上次心跳」, survives a relaunch).
- **Outage anchor**: `netWatch.outageStart`, 24 h stale limit.

## Settings page gotchas

- **All fields save on edit** — switching pages never overwrites in-progress edits; leaving the page ends editing.
- **Empty numeric fields** revert to the previous valid value instead of collapsing to the minimum.
- **Missing selected app** in the dropdown is preserved and labelled "(未找到)" rather than silently cleared.
- **The 启用 checkbox follows the service** — the menu bar can toggle the watchdog while the page is not visible, and a stale checkbox would be written back by the next save (silently re-enabling it). Every other field stays page-owned so an in-progress edit is never overwritten.
- **If the watchdog turns Wi-Fi on to switch, and the switch fails**, Wi-Fi is restored to its previous state (prevents idle radio drain on a machine that normally uses wired ethernet).
- **The location prompt is raised from `pageDidShow()`**, called by `SettingsWindowController.selectPage` next to `refresh()` — never from `refresh()` itself, because status notifications re-run that every 30 s and would re-trigger the prompt (and the log noise) on every tick.

## Dependencies on other systems

- The watchdog uses `KeepAwakeService` implicitly: during a lock-screen session the watchdog keeps running because `-i -s` prevents system sleep even without `-d`. See [Utilities](/openwiki/capability/tools.md) for display-sleep policy.
- The menu submenu is rebuilt whenever `NetWatchService.onStatusChanged` fires, which is wired to `AppDelegate.rebuildStatusMenu()`.
