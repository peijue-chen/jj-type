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

## 5. 关键流程

```
tick (checkIntervalSeconds) → handle(Connectivity)
 ├─ .overseasOK    → 先读三个时长锚点再清；needsRecovery → runRecovery
 │                   否则 phase=healthy + 清 vpnDown/lastError/VPN 退避，并按 R12 发恢复通知
 │                   （坚守专用文案见 R6）→ flush 离线队列 → maybeSendHeartbeat
 ├─ .captivePortal → 记 loginStart；phase=needsLogin；配了凭证就自动重签（tick 驱动，
 │                   两次之间至少 portalAttemptGap = 120s），签成后 phase=recovering 并立刻复检
 ├─ .localOnly     → 在坚守？ 是 → handleGuardOverseasBlock (R6)
 │                            否 → handleVPNDown：只重开 VPN (R5/R7)
 └─ .noLink        → 打开/累加 outageStart → shouldSwitch → runSwitch
                      runSwitch: 按顺序 [kill VPN → join → portal(R13) → probe → bringVPNUp]
                                 全失败 → phase=failed + backoff 300s + (didJoinAny → 挂回切轮询)
tick 末尾 maybeStartGuardAttempt：在备用网络上且还没有回切 deadline → 自动挂上（R8）
                                  到 deadline → startGuardAttempt → performGuardAttempt
回切坚守 → quitVPN → (必要时 join) → 验证 SSID → 网卡绑定探测 + 默认路由验证
           成功 → completeGuardReturn；失败 → restoreBackupAndVPN → scheduleNextGuardCheck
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
9. 建议的自测（`tail -f ~/Library/Logs/JJType/netwatch.log`）：把「断网判定」调到 60s、
   临时把「国外链接」指向一个不通的地址、停在坚守 Wi-Fi 上等一个 tick。
   期望依次出现 `guard wifi overseas blocked (…) — treated as an outage, threshold 60s`
   → `vpn killed before joining backup (ok=…)` → `switch attempt 1/N ssid=…`；
   **不得**出现 `vpn restart start` / `vpn restart: hard kill first`（那说明走了隧道链，
   等于在坚守上打开 OpenVPN，违反 R4/R6）。

## 10. 已知反模式（都曾真实造成故障）

- 「连上 Wi-Fi 就报成功」→ 用户以为备用有效，真断网时才发现那个网络根本出不去。
- 切下一个备用前不 kill VPN → 探测读的是上一条路的成绩，误判成功/失败都有可能。
- `.localOnly` 里清 `outageStart` → 永远达不到阈值，只会在一个不能用的网络上一遍遍重开 VPN。
- 回切轮询要求 phase 是「正常」 → 机器卡在一个 VPN 被封锁的备用上再也不回坚守。
- 「立即回切」重连当前网络 → 自己把自己的连接拆了。
- 把恢复阈值当全局静音 → 短促整网断链的恢复永远不通知。
- 在探测循环里每轮重发 portal 登录 → 十几条错误密码把账号锁死，断网时唯一能用的 Wi-Fi 再也上不去（见 R13）。
- 给 `BackupNetwork` 用合成 `Codable` → 少一个键，整套守护配置静默归零。
