# 网络守护「有线故障时停有线 / 回坚守先开有线」设计稿

> 状态：**设计稿（未实现）**
> 权威规则仍以 `docs/netwatch-rules.md` 为准；本文件是落地前的设计，实现时同步把新增规则
> 写回 `netwatch-rules.md`（R19/R20），并同步 CHANGELOG、版本号、设置页说明。
> 决策记录：权限策略 = **支持所有用户**（引入 privileged helper）；落地顺序 = 先出设计（本文件）。

## 1. 问题

机器可能「有线 + Wi-Fi」同时在线。macOS 的服务顺序里有线通常排在 Wi-Fi 前面，因此只要
**有线的链路还 active、还拿着 IP**，默认路由就在有线上，哪怕这条有线「国内、国外都出不去」。

现状的两条切换链都不碰有线服务：

- `runSwitch → attemptBackupNetwork`：只 `killVPNForNetworkChange` + `joinWiFi`。
- `.localOnly → handleVPNDown → restartVPNOnly → ensureOnBackupNetwork`：同样只 join Wi-Fi。

结果：备用 Wi-Fi 关联成功了，默认路由仍在坏有线上，出不去；`testBackupNetwork` 里那句
「默认路由此刻在别的网卡（插着网线），拔掉网线再测才准确」正是同一个根因，只是没自动处理。

用户期望的两段行为：

1. **切备用时**：先停掉坏的有线，让默认路由落到备用 Wi-Fi。
2. **回坚守时**：先重新打开被停的有线，用「绑网卡」验证它国内 + 国外都通（= 网络恢复了），
   再走「退隧道 + 切回坚守 Wi-Fi」；不通就重新停掉有线、留在备用等下次检查。

## 2. 结论

- 技术上**能做到**，且回坚守一侧的验证逻辑（`performGuardAttempt` 的 `!usingWiFi` 分支、
  R16 的 `testInterface(bindOverseas: true)`、R17/R18）已经铺好，只需在前面插入「开有线 → 验证」。
- 唯一的大改动面是**权限**：`networksetup -setnetworkserviceenabled` 需要管理员权限。
  本机（admin 组）实测无 sudo 可成功，但**标准用户会失败**。既然决策是「支持所有用户」，
  需要一个 root 权限的 privileged helper（见 §5）。

## 3. 术语

| 名称 | 含义 |
|---|---|
| 被停的有线 | 守护因「该有线故障」而用 helper 禁用的网络服务（非 Wi-Fi、非 `bridge0`、非 `utun`） |
| suspend | 禁用有线服务（`networksetup -setnetworkserviceenabled <name> off`） |
| resume | 恢复有线服务（`… on`） |

## 4. 目标行为（状态机增量）

### 4.1 切换链（停有线）

两个「动网卡」入口都插入 `suspendWiredIfNeeded()`（在 `attemptBackupNetwork` 的
`killVPNForNetworkChange` 之前，或在 `ensureOnBackupNetwork` 的 join 循环之前）：

```
suspendWiredIfNeeded():
  primary = primaryNetworkInterface()
  if primary == wifiInterface  →  nothing（当前就在 Wi-Fi 上，无需停有线）
  service = networkServices().first { $0.device == primary }
  if service 不存在 or service 是 Wi-Fi/bridge0/utun → nothing
  if 该 service 已 disabled → nothing（用户自己停过，不动）
  helper.setNetworkServiceEnabled(service.name, off)
  持久化 suspendedWiredService = { serviceName, device, disabledAt }
  日志：wired service suspended (name=…, device=…)
```

要点：

- **只停「默认路由所在的」那一块有线**，靠 `primaryNetworkInterface()`（已是 scutil
  PrimaryInterface，且会跳过 utun）定位；绝不遍历去停所有有线，绝不碰 Wi-Fi 服务。
- **记录来源**：`suspendedWiredService` 由守护写入，恢复时也只恢复这一条——用户手动禁用的
  服务（`disabled == true`）一开始就不会被停，也永远不会被「误恢复」。
- 停有线后默认路由切到已关联的备用 Wi-Fi；若备用还没关联，`attemptBackupNetwork` 随后
  `joinWiFi` 会关联上。顺序上建议**先停有线、再 join**，避免「join 了但路由仍在有线」的窗口。

### 4.2 回坚守链（先开有线）

`performGuardAttempt` 开头（拿 `snapshot` 之后、进入 `!usingWiFi` 分支之前）插入：

```
resumeSuspendedWiredIfAny():
  guard let s = suspendedWiredService else → 原流程不变
  helper.setNetworkServiceEnabled(s.serviceName, on)
  等 linkReady（复用 R15：默认路由所在网卡拿到 gateway + 国内通，最多 20s）
  reach = testInterface(s.device, bindOverseas: true)   // R16：国内+国外都绑到这块有线
  if reach.ok:
      清 suspendedWiredService（记录已闭环）
      继续原流程（此时 primary 回到有线 → usingWiFi=false → 自动走 wiredContext 分支：
      有线预检→退隧道→join 坚守→复测当前路由）
  else:
      helper.setNetworkServiceEnabled(s.serviceName, off)   // 重新停掉，留在备用
      保留 suspendedWiredService
      scheduleNextGuardCheck(...)
      return（本次不切坚守）
```

要点：

- 复用了 R15 的 `linkReady`（刚启用的有线要等几秒拿 DHCP）与 R16 的绑网卡探测，
  所以「有线能访问国内外」的判定口径与现有回坚守预检完全一致，不新造一套。
- 通过后不额外写代码去「切换」——`primaryNetworkInterface()` 会自动重新报告有线，
  现有 `wiredContext` 分支接管后续（退隧道 + 关联坚守 + `currentPathReachable` 复测）。
- 失败路径保留 suspend 记录并 `scheduleNextGuardCheck`，不会卡死也不会丢轮询（R8/R14 语义）。

### 4.3 清理 / 兜底

- `stop(preservingOutage:)` 与 `applicationWillTerminate`：若 `suspendedWiredService` 非空，
  调用 helper 恢复 enable，把用户的有线还回去，再清记录。
- 切换链成功落地（`completeSwitch`）后**保留** suspend 记录（有线仍是坏的，等回坚守才开）；
  只有回坚守成功、或 `stop`/退出、或「该有线已被用户手动修好（下一条探测 `.overseasOK`
  且 primary 回到有线）」时才清。后者可并入 §4.2 的 `resumeSuspendedWiredIfAny` 判断。

## 5. 权限方案：privileged helper（支持所有用户）

`networksetup -setnetworkserviceenabled` 走 `system.preferences.network` 授权
（`allow-root` + `group admin`）。要覆盖标准用户，需要一个以 root 运行的 helper 替 app
执行这条命令。选型：

| 方案 | 是否采用 | 说明 |
|---|---|---|
| 直接 spawn `networksetup` | 作为**降级** | admin 账户免授权可用；标准用户失败 |
| `AuthorizationExecuteWithPrivileges` | 否 | 已废弃，且每次授权交互不适合无人值守守护 |
| AppleScript `do shell script … with administrator privileges` | 否 | 每次弹密码、需要 Automation 授权、断网场景脆弱 |
| **LaunchDaemon + XPC（root helper）** | **采用** | 一次性授权，之后标准用户可用，断网时本地命令照常跑 |

落地形态（二选一，推荐后者，更现代、更省样板）：

- **A. `SMJobBless`**：独立的 `jj-type-netwatch-helper` 可执行 target，嵌入
  `Contents/Library/LaunchServices/`，`SMPrivilegedExecutables`（app 侧）+
  `SMAuthorizedClients`（helper 侧）+ XPC Mach service。
- **B. `SMAppService.daemon(plistName:)`**：macOS 13+ 的注册方式，daemon plist 放在
  `Contents/Library/LaunchDaemons/`，系统弹一次授权框，之后以 root 运行；按需用 XPC 激活。
  —— 项目最低部署 14.0，可用。

两者都需要新增一个 target 进 Xcode scheme（`build-release.sh` 的 `xcodebuild -scheme jj-type`
会自动把它编进 bundle，无需改脚本，但需在方案里加 target 依赖并在发布前核对 bundle 结构）。

XPC 接口**只暴露一个方法**，接口极窄、最小攻击面：

```swift
@objc protocol NetWatchHelperProtocol {
    // name = networksetup 服务名（不是设备名）
    func setNetworkServiceEnabled(name: String, on: Bool,
                                  reply: @escaping (Bool, String) -> Void)
}
```

helper 侧校验：只接受持有约定 bundle id / team id 的连接（`NSXPCConnection` 的 audit token
或 `SMAuthorizedClients` 签名校验），内部用 `Process` 跑 `/usr/sbin/networksetup`，**不暴露
任意 shell、不暴露通用命令执行**。

降级链（app 侧 `WiredServiceManager`）：

1. helper 可用（XPC 连通 + 授权已过）→ 走 helper。
2. helper 不可用（未安装/授权被拒/断连）→ 直接 spawn `networksetup`（admin 账户仍能用）。
3. 两者都失败 → 不阻断原切换链，日志 + 通知说明「无法停/开有线（需要管理员授权）」，
   保持现有行为（退化为「提示拔网线」的现状）。

## 6. 数据模型 / 持久化

新增 UserDefaults 键（跟随 `NetWatchConfig` 的手写 `Codable` 规范，必须
`decodeIfPresent` + `sanitized()` 夹取）：

- `netWatch.suspendedWiredService`：JSON `{ "serviceName": String, "device": String, "disabledAt": Double }`
  （`nil` / 缺键 = 无被停的有线）。独立于 config JSON 单独存，因为它是**运行时状态**，
  跨进程重启要保留（app 崩溃后仍要知道自己停过哪块有线，否则再也回不了坚守）。
- `NetWatchConfig.wiredSuspendEnabled`（默认 `true`）：是否启用「切备用前停有线」。
  关掉后完全退回现状，作为一键回退开关，也方便灰度/排障。

`WiredServiceManager`（app 侧，`@MainActor` 薄封装）持有一个缓存的
`suspendedWiredService`，读自 UserDefaults，写时同步落盘。

## 7. 改动点清单（文件级）

新增：

- `jj-type/NetWatch/WiredServiceManager.swift` —— app 侧封装：XPC 调用 + 降级 + 持久化 +
  suspend/resume 判定（§4 的两个函数 + 清理兜底）。
- `jj-type/NetWatch/NetWatchHelperProtocol.swift` —— XPC 协议（`@objc`，`NSXPCConnection` 两侧共用）。
- helper target `jj-type-netwatch-helper`（无 UI 可执行 + `main.swift` + XPC service 实现 +
  Info.plist / daemon plist）。
- 若走 `SMAppService.daemon`：`Contents/Library/LaunchDaemons/` 下的 daemon plist。

修改：

- `NetWatchProbe.swift`：新增 `setNetworkServiceEnabled(name:on:)`（本地降级实现，
  spawn `networksetup`，返回 `(ok, error)`）与 `isWiredService(_ device:)`（排除 Wi-Fi /
  `bridge0` / `utun` / 无 device 的 VPN 服务）。`networkServices()` / `networkServiceName(forInterface:)`
  已存在，复用即可。
- `NetWatchService.swift`：`runSwitch`、`ensureOnBackupNetwork` 插入 `suspendWiredIfNeeded`；
  `performGuardAttempt` 插入 `resumeSuspendedWiredIfAny`；`stop(preservingOutage:)` 与
  `applicationWillTerminate` 恢复被停的有线；新增 `suspendedWiredService` 运行时状态。
- `NetWatchConfig.swift`：新增 `wiredSuspendEnabled`（手写 `decodeIfPresent` 默认 `true` +
  `sanitized()`）。
- `NetWatchSettingsPage.swift`：新开关 + `fieldExplanation`（后果导向：默认开、关了会怎样）。
- `jj-type/Info.plist` + `jj-type.xcodeproj`：helper target、`SMPrivilegedExecutables` /
  `SMAuthorizedClients`（或 daemon plist 注册）、scheme 依赖。
- `docs/netwatch-rules.md`：新增 R19（切备用前停坏有线）、R20（回坚守先开有线并绑网卡验证 +
  退出/停止时还原）。
- `CHANGELOG.md` + `MARKETING_VERSION 1.50.0` + `CURRENT_PROJECT_VERSION`。

## 8. 新增规则（写回 netwatch-rules.md 的初稿）

- **R19 — 切备用前，若默认路由停在一块「坏有线」上，先停掉它。** 判定「坏」复用切换链的
  触发结论（`.noLink` 触发 runSwitch，或 `.localOnly` 且非坚守触发 ensureOnBackupNetwork）；
  只停 `primaryNetworkInterface()` 对应的、非 Wi-Fi / 非 `bridge0` / 非 `utun` 的服务，
  并持久化 `suspendedWiredService`。已经 `disabled` 的服务绝不碰。
- **R20 — 回坚守前，若有线是被守护停掉的，先重新打开并绑网卡验证，通过才切回坚守。**
  验证口径 = R16（`testInterface(bindOverseas: true)`，国内 + 国外都绑这块网卡）；等就绪
  复用 R15 的 `linkReady`（最多 20s）。不通过就重新停掉、留在备用、`scheduleNextGuardCheck`。
  被停的有线必须在 `stop()` / 进程退出时还原，且只还原守护自己停的那一条。

## 9. 通知 / 日志文案

- 日志（英文，一次性）：
  - `wired service suspended (name=…, device=…)`
  - `wired service resumed for guard check (name=…, device=…)`
  - `wired service re-suspended after failed guard check (name=…)`
  - `wired service change needs admin: …`（降级失败）
- 通知（中文，说真原因/真动作，R11）：
  - 停有线：`网络守护已暂停故障有线「<服务名>（enX）」，切换默认路由到备用 Wi-Fi`
  - 回坚守前开有线失败：`切回坚守前未能恢复有线「<服务名>」，留在备用 Wi-Fi，下次检查 <时间>`
  - 需要授权：`停/开有线需要管理员授权，请在系统设置授予或使用管理员账户`

## 10. 自测清单（`tail -f ~/Library/Logs/JJType/netwatch.log`）

1. **停有线**：插着网线（有线坏），断网判定调 60s，停在坚守 Wi-Fi 上等一个 tick，期望依次：
   `guard wifi overseas blocked …` → `vpn killed before joining backup` →
   `wired service suspended (name=…)` → `switch attempt 1/N ssid=…`；
   切换成功后默认路由应在备用 Wi-Fi（`primaryNetworkInterface()` == 无线网卡）。
2. **回坚守先开有线**：保持有线坏，等回切检查，期望：
   `wired service resumed for guard check` → `guard attempt: wired check ok=false` →
   `wired service re-suspended after failed guard check` → `guard next check scheduled`；
   **不得**出现 `switch attempt`（不得因为回切失败去切备用，R18 语义在有线场景继续成立）。
3. **回坚守成功**：把有线修好，等下一次回切，期望：
   `wired service resumed for guard check` → `guard attempt: wired check ok=true` →
   `guard attempt: quit vpn` → `guard return succeeded`，网络 = 有线、Wi-Fi 已关联坚守、隧道已退。
4. **清理**：停掉守护（或退出 app），期望出现恢复有线的日志，`networksetup -getnetworkserviceenabled`
   读回 `Enabled`，`suspendedWiredService` 清空。
5. **降级**：非 admin 账户 + 无 helper，期望日志 `wired service change needs admin`，
   原切换链照常（退回现状），通知说明需要授权。

## 11. 风险与回滚

- **短断流窗口**：回坚守开有线后，默认路由短暂回到「正在拿 DHCP 的坏有线」，这段时间断流。
  靠「开 → linkReady → 绑网卡测 → 失败立即停回去」压缩窗口，无法完全消除；这是本方案固有代价。
- **helper 安全面**：root 进程，XPC 只暴露一个窄方法 + 调用方签名校验；绝不开放通用命令执行。
- **误动用户配置**：只停 primary、只停守护自己记录的服务；已 disabled 不碰；退出/停止还原。
- **回滚**：`wiredSuspendEnabled = false` 一键退回现状（不引入任何新行为）。

## 12. 开放问题（实现前确认）

1. 权限载体选 **A（SMJobBless）** 还是 **B（SMAppService.daemon）**？建议 B（更少样板、macOS 13+）。
2. 是否要加一个设置页开关单独控制「回坚守先开有线」，还是与 `wiredSuspendEnabled` 共用一个开关？
3. helper 首次授权弹窗的引导文案与时机（守护启用时弹，还是首次真的需要停有线时才弹）。
