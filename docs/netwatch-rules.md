# 网络守护（NetWatch）需求与规则

> **修改 `jj-type/NetWatch/` 下任何文件之前，先读完这份文档。**
> 这里的规则不是建议，是这个功能存在的理由——大部分条款来自真实事故：只连上国内网的 Wi-Fi
> 被「测试连接」报成「可正常上网」、切下一个备用时没结束隧道导致探测读的是老路、回切轮询因为
> 只认「正常」状态而永远卡在一个不能用的备用网络上、日志里一小时十次 15–30 秒的抖动。
> 违反其中任何一条，都会让守护在某个真实场景下失效，而且往往只在断网那天才看得出来。
>
> 生成版文档（`openwiki/capability/network-watchdog.md`）由 OpenWiki 工作流维护，
> **不要手写**；本文件是唯一的人工权威来源，改了行为就同步改这里。

## 1. 这个模块要解决什么

用户的机器靠「网络本身 + OpenVPN」拼出一条能出国的路，任何一层都可能单独坏掉：

- 主 Wi-Fi 会整段断（关联掉、DHCP 断、AP 死）。
- 备用 Wi-Fi 连得上、国内通，但**封 VPN 服务器**（酒店/办公网常见）——这时「连上了」
  完全不代表「能用了」。
- 有些网络连上之后必须先过**网页认证（深信服一类的 portal）**，否则每个请求都落在登录页。
- 隧道（OpenVPN）会自己掉，而国内一切正常——不能因此切网络。
- 网络本身可能已经是另一套 VPN 提供的，所以**判定必须看「能不能出国」，不能看「VPN 客户端在不在跑」**。

守护要做的事：探出到底哪一层坏了 → 用最**小**的动作修好（该重开隧道就重开，该切网络才切）→
修好/修不好都用人话通知，且通知里说的原因必须是真的原因。

## 2. 名词

| 名称 | 含义 |
|------|------|
| 主网络 | 当前默认路由所在的网络（可能是 Wi-Fi、有线，也可能本身就是套 VPN） |
| 备用网络 | 用户配的有序 Wi-Fi 列表，**最靠前 = 最优先**，断网时按顺序尝试 |
| 坚守 Wi-Fi | 「不管外面怎样，我都想回到这个 Wi-Fi」的那一个；**与 OpenVPN 互斥** |
| 出国的路 | `overseasProbeURL` 能否拿到 2xx/3xx。这是唯一的「能用」证据 |
| 三层判定 | 链路连上 → 网页认证通过 → 出国的路通（见 §4） |

## 3. 探测：三层判定是唯一合同

`NetWatchProbe.probeConnectivity(overseasURL:domesticURL:)` 返回 `Connectivity`：

| 结论 | 含义 | 允许的反应 |
|------|------|-----------|
| `.noLink` | 链路/网关/国内全断 | 计入断网时长 → 到阈值切备用 |
| `.captivePortal` | 请求被门户劫持 | 自动做 portal 登录（配了凭证时），否则提示「需要网页登录」 |
| `.localOnly` | 国内通、国外不通 | **在备用网络上** = 隧道掉了 → 只重开 OpenVPN，**绝不切网络**；<br>**在坚守 Wi-Fi 上** = 这个网络真断了 → 走切备用（R6） |
| `.overseasOK` | 出国的路通 | 正常，清锚点 |

必须保持的探测性质：

- **国外探测不绑定网卡**（它证明的是「现在这条路能不能出国」，走的是默认路由/隧道）；
  **国内探测绑定 Wi-Fi 网卡**（`curl --interface`）。换成全局探测会把有线的功劳记给 Wi-Fi。
- 只有 **HTTP 2xx/3xx** 算通（`--max-redirs 0`，跟 `curl -f` 不同：门户跳转必须是 3xx 才能被
  识别成门户而不是「通」）。4xx/5xx 一律算不通。
- 门户指纹只探 `http://captive.apple.com/hotspot-detect.html` 一个端点，不要加。
- `probeConnectivity` 在跑 HTTP **之前** 就提交 `NetWatchNetworkLabel`（「我现在在哪个网络」），
  tick 里靠它同步判断当前网络。不要在主 actor 上为了这个再 spawn 一次 `networksetup`。
- 判定必须与「VPN 客户端在不在跑」「utun 有没有地址」无关——那些只能作为日志细节。
- **探测函数自己不打周期性日志。** `probeConnectivity` 每次 tick 都跑，里面每轮的
  `note`（曾经是 `overseas … while domestic ok — checking captive portal`）会在一次真实
  故障里刷出两百多行，把真正的事件挤出日志。层与原因由 tick 侧的 `shouldLogCheck`
  节流输出（健康 30 分钟一次、降级 5 分钟一次），探针内部只在**真正发生动作**时写
  （kill 进程、重启 VPN、网页登录）。

## 4. 硬性规则

- **R1 — 三层都过才算成功。** 「连上备用 Wi-Fi」≠「能上网」。任何声称成功的判定都必须同时有：
  链路连上 + （需要时）网页认证通过 + 在这个网络上出国的路通（直连或 OpenVPN 起得来）。
  落点：`runSwitch` 用 `attempt.usable` 且 `vpn.ok`；`testBackupNetwork` 用同一批函数。
- **R2 — 每加入一个网络之前先 kill OpenVPN。** 半开隧道会把默认路由留在上一个网络，
  于是探测报的是老路的成绩，新网络的流量还可能黑洞直到客户端重启。规则落在
  `attemptBackupNetwork` 的第一步（`killVPNForNetworkChange` → `forceKillVPN`），
  所以自动切换、回切失败的恢复链（`restoreBackupAndVPN`）、「测试连接」三条路径都自动覆盖——
  **任何新增的"动网卡"入口都必须走 `attemptBackupNetwork`，不要自己调 `joinWiFi`**。
  现存的两个例外都自带前置停止，不要再加第三个：`ensureOnBackupNetwork`（VPN 重连前的备用网络
  预检）在循环前先 `killVPNForNetworkChange`；`tryReturnToGuard`（切回坚守）先 `quitVPN`，
  且它的验证是**绑定网卡**的探测，旧隧道伪装不了结果。
  坚守侧的 `handleGuardOverseasBlock` 也先杀一次（半开隧道正是"国外不通"的头号嫌疑）。
  用 `forceKillVPN`（SIGKILL + 等 utun 消失），不是 `quitVPN`——`--quit` 在 GUI 卡死时静默无效。
- **R3 — 备用列表按顺序走，一个失败不吞掉整条链。** 某个网络「连上但 VPN 起不来」要
  **继续下一个**，并且把每个网络的失败原因各自记下来（`failures` 列表），通知里逐条列出。
- **R4 — 坚守 Wi-Fi 永远不跑 OpenVPN。** 切回坚守只 `quitVPN`，回切过程中**绝不**重新打开它
  （`tryReturnToGuard`）。坚守上出现「国内通、国外不通」时，答案不是「开 VPN 试试」。
- **R5 — 「只能上国内网」在备用网络上不是断网。** 它只触发重开隧道，不进切换链。
  `outageStart` 只在**没有 pending 恢复链**时才清（`if !needsRecovery`）——提前清会让
  恢复通知报「未能确定中断时长」。另外 `vpnTestEnabled` 关闭时**不许**报「正常」：
  国外的路仍然是断的，绿灯会把故障藏起来。
- **R6 — 坚守 Wi-Fi 上「国外不通」= 这个网络真断了。** 坚守不跑 VPN，出不去就等于它不能用。
  处理方式和 `.noLink` 共用同一套锚点/阈值/冷却（`outageThresholdSeconds` +
  `switchCooldownSeconds` + `backoffUntil`），到点后走完整备用顺序；期间只 kill 隧道一次
  （`guardTunnelKilled`），因为**半开隧道正是这个结论的头号嫌疑**，但每 30 秒杀一次会抢用户
  手动的连接。措辞用「坚守 Wi-Fi 国外访问中断」，不许写「主网络中断」。
- **R7 — 同一个备用网络上连续 3 次重开 VPN 失败就升级换网络。**
  `vpnRestartEscalationAttempts = 3` → `escalateToOtherBackups`（前提是已在备用网络上）。
  重开之间是指数退避（120s 起，×2，上限 30 分钟），不要改成固定间隔。
- **R8 — 回切坚守的轮询必须一直往前走。** 每次尝试（成功或失败）都要
  `scheduleNextGuardCheck`，让下一次有个未来的 deadline；`guardPollPhaseAllows` 故意**不要求**
  phase 是「正常」——在哪个网络是独立问题，曾经因为只认「正常」而永远卡在一个没用的备用上。
  整条备用链失败但机器已经落到某个备用（`didJoinAny`）时也必须挂上轮询。
- **R9 — 「立即回切」绝不重连当前网络。** 已经关联在目标网络上时只做检测
  （`joinNeeded = false`）；重关联会把已有连接拆掉，配合 `networksetup -forget` 会直接造成断网。
- **R10 — 凭证只进钥匙串。** 服务 `com.aigens.jj-type.netwatch`，Wi-Fi 密码 account = SSID，
  portal 密码 account = `portal:<SSID>`。UserDefaults 里只允许出现 SSID / 登录网址 / 登录账号，
  **永远不允许出现密码**；UI 的「显示密码」只是读回钥匙串，不落盘。按 SSID 分键，所以改 SSID
  就自动让旧凭证退休（这正是要的效果）。
- **R11 — 通知要说真原因、真动作。** 每条消息固定四层信息：为什么（探测证明到的那一层）、
  做了什么（切了哪个网络 / 有没有重启 VPN / 只做了网页认证）、当前网络标签、网卡；备用链整体
  失败时**逐个网络**写原因，不能只怪列表里第一个。曾经出现过的失真文案：只连上国内网却写
  「已连上并可正常上网」、真的断过网却写「未能确定中断时长」、坚守上国外不通写成「主网络中断」。
  不许夸大（「已自动恢复」）、不许含糊（「网络异常」）——用户会照这条消息决定要不要出门找网线。
- **R12 — 恢复通知有下限，但整网断链没有。** `recoveryNoticeMinSeconds`（默认 60）只过滤
  没走切换链的短暂降级（隧道抖一下）；`noLink` 的真断网**无论多短都要**通知恢复，备用链路的
  恢复也总是通知（它前面已经有切换消息）。别把阈值当成静音开关用到所有路径上。
  注意 R6 之后坚守上的国外封锁也会打开 `outageStart`，所以它也属于「无论多短都通知」这一类——
  这是有意的：那个网络确实整段出不去。
- **R13 — 网页认证有 POST 预算，不许按轮重发。** 一个备用网络在一次尝试里最多提交
  **3 次** portal 登录，而且**一旦被拒绝（或被判定为「该网络未配置认证信息」）就立刻结束这个网络**，
  带着原因去试下一个。曾经 `attemptBackupNetwork` 在 12 轮 ×2 秒的探测循环里每轮都发一次，
  等于对着同一个登录页连打 11 次错误密码——门户类设备（深信服 AC 一类）普遍有「多次失败锁定账号」，
  锁了之后这台机器就再也上不了这个 Wi-Fi，而这正是断网时要依赖的那条路；顺带还白烧 20 秒。
  被拒绝的凭证不会在几秒内自己变对，重试没有收益。tick 驱动的「认证过期自动重签」另有限流
  （`portalAttemptGap = 120s`），不要因为这条规则放宽它。
- **R14 — 回切坚守的 deadline 只能「补」，不能被失败链「推」。** 「首次回切等待」
  （`guardCheckDelaySeconds`，默认 30 分钟）是**刚落到备用网络时的沉降时间**，能重排它的只有：
  切换成功（`completeSwitch`）、VPN 前置检查真的换了网络（`ensureOnBackupNetwork`）、
  升级/重启后发现已经停在备用网络上补挂一次（`maybeStartGuardAttempt`）、
  以及网络恢复时把过期的 deadline 提前（`refreshGuardDeadlineAfterRecovery`）。
  失败链只能用 `ensureGuardPollArmed`（**只在没有 deadline 时**挂一个），
  绝不能调用会重置的 `armGuardPollIfNeeded`：长故障里这条链每 ~30 分钟（VPN 退避上限）失败一次，
  每次都把整个沉降时间推后，deadline 就永远到不了——
  2026-12-31 的真日志里 `guard poll armed` 出现 6 次、2.7 小时里 **0 次**回切尝试，
  机器整晚停在一个打不通 VPN 的备用 Wi-Fi 上。另外**网络自行恢复时要把未来的 deadline 提前到下一次检查**
  （`refreshGuardDeadlineAfterRecovery`）：同一个日志里网络 09:08 恢复，deadline 却还停在 09:35，
  机器带着 OpenVPN 又在救援链路（有线）上多待了 27 分钟。恢复=沉降期已过。唯一的例外是「切换冷却」
  （`switchCooldownSeconds`）：刚换过网络的那几秒不许立刻拆掉它。
- **R15 — 打开 OpenVPN 之前必须确认「链路已连上 + 国内已通」。** 判定在
  `NetWatchProbe.launchVPN` 的入口（`linkReady`），所以重启、切换、恢复后重启、设置页「立即测试 VPN」
  四条路径全部覆盖。两个理由都是真事故：一是网络还在关联 / 等 DHCP 时就点开客户端，它自己连不上，
  日志和通知却写成「OpenVPN 未能建立」，把「网络还没连好」误诊成「VPN 有问题」；
  二来国内都不通时打开它只是白等 60 秒。等待（最多 20 秒、2 秒一轮）是规则的一部分——
  刚连上的 Wi-Fi 拿到地址要几秒，探测一次就下结论必然误报。只判到「国内」为止：出国的路要等隧道起来才能证。
  国内探测**绑定网卡**，半开隧道吞不掉它（这是最常触发重启的那种状态）。而这个「哪块网卡」
  只认**默认路由所在的那块**（`primaryNetworkInterface`，没有才退回遍历）：隧道骑的就是它，
  插着的另一块活动网卡不许替它回答「已经连上了」。
- **R16 — 有线能不能独自出得去，决定要不要为回切坚守退出 OpenVPN。** 坚守与 OpenVPN 互斥，
  回切的第一件事就是退出隧道，所以有线预检必须把国外也**绑到这块网卡**上测
  （`testInterface(bindOverseas: true)`）。不绑的话，国外那一层是由隧道回答的，预检通过 → 退出隧道 →
  默认路由不通 → 判定失败 → 恢复流程把机器挪到备用 Wi-Fi 再重开隧道：纯属折腾，而且还离开了用户想要的坚守。
  有线自己出不去时保留 OpenVPN、等下一次检查，并在日志里写清原因。
- **R17 — 有线开机也要主动收敛到「坚守已关联 + 不跑 OpenVPN」的完整起点。** 用户的真实拓扑是
  「有线与坚守是**同一个网络**，两者一般都能访问国内外」，所以有线上线时的稳态是：
  **有线承担流量 + 坚守 SSID 已关联 + 不跑 OpenVPN**。原来看守只在「已经停在某条备用 Wi-Fi 上」
  时才补挂回切 poll（`guardNextCheckAt` 在首次故障前一直是 nil），这个稳态只能靠手动达成，
  早前救援留下的隧道也会一直挂着。现在 `maybeStartGuardAttempt` 对「默认路由在有线 + 坚守未关联
  **或**隧道进程还在跑」也挂一次等待（`armGuardPollOnWiredColdStart`，关联/进程最多每 5 分钟查一次，
  不许每 tick 读 CoreWLAN）。要不要真的退隧道仍由尝试本身判：有线预检（R16）过了才退。
  已经是「坚守已关联 + 无隧道」时**不**挂——那就是稳态，反复挂只会每次重连同一个 Wi-Fi
  （断一下链路）并重复发通知。
- **R18 — 从有线发起的回切失败，绝不许切到备用网络。** Wi-Fi 路径的失败修法是
  「按备用顺序找一个真能用的备用并重开 OpenVPN」，因为有线那条路已经没了；从有线发起时情况相反：
  机器本来连得通，预检（R16）也已证明这条线自己国内 / 国外都通，而回切只做「退隧道 + 关联 Wi-Fi」
  两件事。此时因为 Wi-Fi 关联失败就把机器挪到备用 Wi-Fi，等于用一条能用的有线去换一条未知的无线，
  还要重开隧道——用户看到的是「好好的网被我自己的守护弄断了」。所以
  `settleWiredAfterFailedGuardAttempt`：先复测这条线（绑网卡），仍通就什么都不动；
  线自己不通国外但国外链接仍可达（隧道还在）就不动；  真断了才在**这条有线**上重开 OpenVPN。
- **R19 — 切备用前，若默认路由停在一块「坏有线」上，先停掉它。** 有线链路还在、还拿着 IP 时，
  macOS 服务顺序会让默认路由继续走有线，备用 Wi-Fi 关联上了也上不了网。判定「坏」复用切换链的
  触发结论（`.noLink` 触发 `runSwitch`）；只停 `primaryNetworkInterface()` 对应的、非 Wi-Fi
  的服务（`wiredSuspendEnabled` 关闭时不做任何事），并把 {服务名, 设备, 时间} 持久化到
  `netWatch.suspendedWiredService`（`WiredServiceManager`）。已经 `disabled` 的服务绝不碰，
  用户手动禁用的有线也永远不会被「误恢复」。
- **R20 — 回坚守前，若有线是被守护停掉的，先重新打开并绑网卡验证，通过才切回坚守。** 验证口径 =
  R16（`testInterface(bindOverseas: true)`，国内 + 国外都绑这块网卡），就绪等待复用 R15 的
  `linkReady` 语义（最多 20s，等 DHCP）。通过 → 清记录、继续原流程（默认路由回到有线，自动走
  `wiredContext` 分支：有线预检 → 退隧道 → join 坚守 → 复测）；不通过 → 重新停掉、留在备用、
  `scheduleNextGuardCheck`。被停的有线必须在 `stop()` / 进程退出时还原（`restoreSuspendedWiredIfAny`，
  只还原守护自己停的那一条），启动时若有残留记录也要对账（`resumeSuspendedWiredIfAny`）。

## 5. 关键流程

```
tick (checkIntervalSeconds) → handle(Connectivity)
 ├─ .overseasOK    → 先读三个时长锚点再清；justRecovered 时把未来的回切 deadline 提前到下一次检查（R14）；
 │                   needsRecovery → runRecovery
 │                   否则 phase=healthy + 清 vpnDown/lastError/VPN 退避，并按 R12 发恢复通知
 │                   （坚守专用文案见 R6）→ flush 离线队列 → maybeSendHeartbeat
 ├─ .captivePortal → 记 loginStart；phase=needsLogin；配了凭证就自动重签（tick 驱动，
 │                   两次之间至少 portalAttemptGap = 120s），签成后 phase=recovering 并立刻复检
 ├─ .localOnly     → 在坚守？ 是 → handleGuardOverseasBlock (R6)
 │                            否 → handleVPNDown：只重开 VPN (R5/R7)
 └─ .noLink        → 打开/累加 outageStart → shouldSwitch → runSwitch
                      runSwitch: 按顺序 [suspend 坏有线(R19) → kill VPN → join → portal(R13) → probe → bringVPNUp]
                                 全失败 → phase=failed + backoff 300s + (didJoinAny → ensureGuardPollArmed，R14)
tick 末尾 maybeStartGuardAttempt：在备用网络上且还没有回切 deadline → 自动挂上（R8）
                                  默认路由在有线上、坚守未关联或隧道还在跑 → 也挂一次（R17）
                                  到 deadline → startGuardAttempt → performGuardAttempt
OpenVPN 的每一次启动（launchVPN）：先 linkReady —— 链路连上 + 国内（绑网卡）通，否则不启动（R15）
回切坚守 → 先恢复被停有线并绑网卡验证(R20) → quitVPN → (必要时 join) → 验证 SSID → 网卡绑定探测 + 默认路由验证
           有线为主时：国外也绑到有线上测，过不了就不退出隧道（R16）
           成功 → completeGuardReturn；失败 → 有线场景留在有线（settleWiredAfterFailedGuardAttempt，R18）
                                                   Wi-Fi 场景 restoreBackupAndVPN → scheduleNextGuardCheck
```

- 阈值/冷却判定集中在 `shouldSwitch`：`outageStart` 存在 + 达到 `outageThresholdSeconds`
  + 不在 `backoffUntil` + 距 `lastSwitchAttempt` 超过 `switchCooldownSeconds`。新故障场景要复用
  这个门，不要另写一套计时。
- 心跳的锚点意思是「上一条心跳确实发出去了」，**恢复时不再重排**（只有唤醒重排，因为间隔算的是
  清醒时间）。曾经每次 `localOnly` 抖动都把下一心跳推后一整个周期（实测 3–5 小时不发）。
- 所有阻塞工作都在 `Task.detached` 里调 `nonisolated` 的 `NetWatchProbe`；主 actor 上不许跑子进程。
- 每一步都要 `NetWatchLog.note(...)`。**release 构建的 NSLog 既不进统一日志也不进 stderr**，
  文件日志是唯一排障通道。

## 6. 「测试连接」与线上判定必须一致

`testBackupNetwork(ssid:)` 是用户配置时的唯一验证入口，它必须真的走 R1/R2：kill VPN → 关联 →
（需要时）portal 登录 → 分层探测 → 在这个网络上把 OpenVPN 起起来。三条不可退让：

1. 不许在「连上 + 国内通」时报绿。曾经的成功文案是「已连上并可正常上网」，而日志显示
   `layer=localOnly`——按备用网络的合同它不算可用。
2. 结论必须落在**这个网络**上。若默认路由此刻在别的网卡（插着网线），要明说
   「国外这一层不能算作该 Wi-Fi 的成绩，拔掉网线再测才准确」（`primaryNetworkInterface` 对比）。
3. 测完保持在那个网络上，让用户能真的验证；文案里带上网卡名。

## 7. 配置项与取值范围

全部集中在 `NetWatchConfig.sanitized()`，UI 填错不许把守护变成死循环：
`checkIntervalSeconds` 10–3600、`outageThresholdSeconds` 30–86400、`switchCooldownSeconds`
60–86400、`vpnGraceSeconds` 30–86400、`vpnWaitSeconds` 10–600、`recoveryNoticeMinSeconds`
0（=关闭下限）–86400、`heartbeatIntervalSeconds` 300–86400、`guardCheckDelaySeconds`
60–86400、`guardCheckIntervalSeconds` 300–86400；备用列表去空、去重（保留首次出现，因为
回退顺序就指向它）。

**新增字段时必须手写 `decodeIfPresent` 默认值**（`NetWatchConfig` / `BackupNetwork` 都是
手写 `Codable`）：合成解码把所有键当必填，老配置缺一个键会让整个 config 解码失败并**静默重置
用户全部设置**。历史遗留键走 `LegacyBackupKeys` 提升。

## 8. 设置页要求

- 每个阈值/开关下面都要有一条 `fieldExplanation(标题, 正文)`（卡片内的两行小字：11pt 半粗标题
  + tertiary 正文），内容写**后果**而不是术语：默认值是多少、调大会怎样、调小会怎样。
  新增字段时同时补这条说明，不要把它塞回上面那段长 hint。
- 备用卡片必须写清「按顺序尝试、第一个失败才试第二个」和三层成功的定义；坚守卡片必须写明
  「坚守不与 OpenVPN 同时使用」和 R6 的处理方式。
- 破坏性/耗时的动作（测试连接）先确认再执行，并在确认里说明耗时（20–40 秒，VPN 最长 2 分钟）。
- 密码框只在钥匙串里往返：`PasswordField` 用 secure + plain 双字段切换实现「显示明文」，
  getter 读当前可见的那个、setter 同时写两个；密码写入钥匙串的前提是
  `passwordOwner == 本行 SSID`（owner 只在密码框自身结束编辑时更新，**绝不**随 SSID 输入前移）。

## 9. 改这个模块之前的检查清单

1. 新逻辑有没有破坏 §4 的某条硬规则？（尤其 R2/R4/R5/R8）
2. 有没有在坚守侧调用 `launchVPN` / `restartVPN`？——应当没有。
3. 有没有清除 `outageStart` 的分支？——只有 `.overseasOK` 和「已判定为隧道问题」能清。
4. 每条 `netwatch.log` 里出现的新短语，能不能在 30 秒内解释它对应哪个真实动作？
5. 通知文案是否描述了**真实**发生了什么（层、网络、动作、时长）？
6. 新增配置键是否带 `decodeIfPresent` + `sanitized()` 夹取？
7. 设置页说明是否同步（对应卡片的 `fieldExplanation` + 长 hint）？
8. 版本号（`MARKETING_VERSION` + `CURRENT_PROJECT_VERSION`）与 `CHANGELOG.md` 是否一起改了？
9. 有没有新增会**每次 tick** 都写的日志？（探针里尤其容易踩，见 §3 最后一条）
10. 有没有在多条路径上各自写「打开 OpenVPN」？（应当只有 `launchVPN` 一个入口，R15）
11. 建议的自测（`tail -f ~/Library/Logs/JJType/netwatch.log`）：把「断网判定」调到 60s、
    临时把「国外链接」指向一个不通的地址、停在坚守 Wi-Fi 上等一个 tick。
    期望依次出现 `guard wifi overseas blocked (…) — treated as an outage, threshold 60s`
    → `vpn killed before joining backup (ok=…)` → `switch attempt 1/N ssid=…`；
    **不得**出现 `vpn restart start` / `vpn restart: hard kill first`（那说明走了隧道链，
    等于在坚守上打开 OpenVPN，违反 R4/R6）。
12. 回切相关的自测：停在备用 Wi-Fi 上，把「首次回切等待」调到 60s 并让断网链反复失败
    （例如临时把国外链接指向不通地址），确认 `guard poll armed` **只出现一次**、随后出现
    `guard attempt start`；再把网络恢复，确认出现 `guard poll pulled in after recovery`。
13. 隧道相关的自测：拔掉网线 / 关掉 Wi-Fi 等一次重启，期望只有
    `vpn launch skipped: network not ready (…)`，**不得**出现 `vpn restart start` 之后才开始报错
    （那说明没有遵守 R15）。
14. 「完整起点」自测：插着网线（有线与坚守同一个网络）启动守护，期望出现一次
    `guard poll: wired route … → starting the return wait` + `guard poll armed`，
    随后 `guard attempt start` → `guard return succeeded`，日志里网络应是有线、Wi-Fi 已关联坚守、
    OpenVPN 已退出；之后再让它跑几个 tick，**不得**再出现新的 `guard poll armed`
    （那说明稳态判断失效，会每隔一段时间重连同一个 Wi-Fi，违反 R17）。
15. 有线场景的回切失败自测：插着网线，把坚守 SSID 临时改成一个不存在的网络触发一次回切，
    期望日志是 `guard attempt failed: … keeping the wired link, no backup switch` +
    `wired still usable on its own`，**不得**出现 `switch attempt` / `guard restore: join backup`
    （那说明把一条能用的有线换掉了，违反 R18）。

## 10. 已知反模式（都曾真实造成故障）

- 「连上 Wi-Fi 就报成功」→ 用户以为备用有效，真断网时才发现那个网络根本出不去。
- 切下一个备用前不 kill VPN → 探测读的是上一条路的成绩，误判成功/失败都有可能。
- `.localOnly` 里清 `outageStart` → 永远达不到阈值，只会在一个不能用的网络上一遍遍重开 VPN。
- 回切轮询要求 phase 是「正常」 → 机器卡在一个 VPN 被封锁的备用上再也不回坚守。
- 「立即回切」重连当前网络 → 自己把自己的连接拆了。
- 把恢复阈值当全局静音 → 短促整网断链的恢复永远不通知。
- 在探测循环里每轮重发 portal 登录 → 十几条错误密码把账号锁死，断网时唯一能用的 Wi-Fi 再也上不去（见 R13）。
- 给 `BackupNetwork` 用合成 `Codable` → 少一个键，整套守护配置静默归零。
- 失败链每轮都重排「首次回切等待」→ deadline 永远不到，整晚不回坚守（见 R14）。
- 网络恢复后还让救援链路（有线 + OpenVPN）继续跑半小时才想起回切 → 用户以为守护坏了（见 R14）。
- 网络还没连好 / 国内不通就打开 OpenVPN → 客户端连不上，日志和通知把它说成「VPN 有问题」（见 R15）。
- 有线预检不绑网卡 → 隧道替有线回答了「国外能通」，退出隧道才发现出不去（见 R16）。
- 有线开机从不安排回切 → 「有线 + 坚守已关联 + 不跑 OpenVPN」的稳态只能手动达成，救援留下的隧道一直挂着（见 R17）。
- 有线发起回切失败后去切备用网络 → 用一条能用的有线换一条未知的无线，还重开隧道（见 R18）。
