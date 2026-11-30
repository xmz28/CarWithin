# CarWithin 实时通知设计（v2 · 会话状态与保活可见性）

> 依据：《实时通知设计规范（跨项目复用版）》（下称「规范」）。
> 原型：[锁屏与灵动岛](prototypes/session-live-activity/01-lock.png) · [应用内与保活](prototypes/session-live-activity/02-app.png)
> 目标平台：iOS 16.1+（ActivityKit）；应用最低 iOS 16.0，低版本 / Catalyst / 用户关闭实时活动时静默降级。
> 状态：**设计稿，未实现**。验收通过后再落地。
> 上一版「更新下载批次」设计已归档：`docs/archive/update-batch-notification-design-v1.md`。

---

## 0. 结论

1. CarWithin 的实时通知主场景不是下载，而是**一个 CarPlay 会话**：连接模式、连接状态、画面去向、后台是否还活着。会话没有总数，所以**不做百分比、不做剩余时间**，用状态型实时活动。
2. 一个会话 = **一个** Live Activity 实例；锁屏、灵动岛、主界面共用同一份会话快照。
3. 卡面三层信息：**连接模式**（本机 / 投送 iPad / 接收设备）与**输出方式**（浏览器 / CarLife / AirPlay / 仪表）、**阶段**（启动 / 等待 / 运行 / 重连 / 中断 / 停止）、**后台健康**（正常 / 已恢复 N 次 / 已关闭 / 心跳过期）。
4. 60 秒心跳 + 120 秒 `staleDate`：应用被挂起或回收后，系统把活动标为 stale，视图变暗并提示「可能已暂停」，点按回到 App 恢复。

5. **必须先说清的边界：实时活动不能给 App「续命」。** iOS 不为 Live Activity 提供后台执行时间；应用被挂起后活动仍在，但心跳会停。真正维持 CarPlay 会话的仍是现有的静音音频、画中画、蓝牙中央与看门狗。实时活动承担的是**保活的仪表盘与告警面**：可见、可验证、可回跳。若要把「活动是否额外延长存活」作为硬指标，先做真机 A/B（§5.5），不要把它写进承诺。

---

## 1. 为什么不是进度条（规范 §1）

| 判定项 | 会话 | 结论 |
| --- | --- | --- |
| 有总数？ | 没有。启动、连接、等待接收端、首帧、保持，阶段时长不可预测 | 不能用百分比 |
| 会离开前台？ | 会，锁屏后仍要出画面 | 需要实时表面 |
| 有明确终态？ | 有：用户停止 / 连接断开 / 保活失败 | 需要终态总结 |

规范 §1 对「没有总数」的裁决是：用不确定进度条或**仅状态文案**，**禁止伪造百分比**。本设计选择状态文案 + 系统计时，不画进度条。

规范的三动词进度端口只收计数，无法表达「浏览器 / 仪表 / 后台保持」。因此本设计定义**会话端口**（§3），保留规范的核心不变量：一个批次一个表面（I2）、端口不传文案与用户数据（I6）、异常吞噬（I1）、单一文案表（R-COPY-5）。这是对规范的**有意扩展**，不是复用进度端口。

---

## 2. 会话模型

### 2.1 会话是什么

从用户点「启动本机 CarPlay」到「停止」之间的完整过程。一个会话包含：

| 维度 | 取值 | 说明 |
| --- | --- | --- |
| 连接模式 | 本机 CarPlay / 投送到 iPad / 接收其他设备 | 来自主界面的 `modeControl` |
| 输出方式 | 本机 / 浏览器 / CarLife / AirPlay / 仪表 | 来自「当前输出」的 `HeadUnitOutput` |
| 阶段 | starting / waiting / running / reconnecting / interrupted / stopped | 见 §2.2 |
| 后台健康 | normal(restarts) / disabled / interrupted | 来自 `BackgroundKeepAlive` + 画中画 |
| 接收端 | 0…4 台 | 浏览器模式取 `VideoOutputServer` 的真实 viewer 数 |
| 时长 | 开始时间 | 由系统计时器渲染，不靠 App 刷新 |
| 心跳 | 最近一次写入活动的时间 | 60 秒一次，用于过期判定 |

### 2.2 阶段

```text
idle ──开始──▶ starting ──首帧──▶ running ──用户停止──▶ stopped
                  │                 │  ▲
                  │                 │  └── reconnecting（断线重连 / 仪表重试）
                  │                 ├── waiting（浏览器 0 台 / 等待车机）
                  │                 └── interrupted（音频/画中画保活失效，看门狗未恢复）
                  └──失败──────────▶ stopped（带原因）
```

- `starting`：已点启动，未出首帧。显示已用时间与当前子阶段（正在连接 / 等待 iPhone / 等待首帧），无百分比。
- `waiting`：输出服务已起，但没有接收端。标题仍是「等待接收」，不是「运行中」——避免用户误以为画面已经在车机上。
- `running`：至少有一个接收端（浏览器）或仪表已确认收流，或本机已出画面。
- `reconnecting`：仪表 / CarLife / AirPlay 断开后重试中；显示重试次数，不显示倒计时。
- `interrupted`：**App 自己知道**保活失效（音频停了、画中画没接住、看门狗放弃）。与 stale 不同：interrupted 是应用还活着时的自述，stale 是系统在心跳停止后的推断。
- `stopped`：终态，给一次总结；10 秒后收起。

### 2.3 后台健康

| 状态 | 触发 | 卡面 |
| --- | --- | --- |
| `normal(restarts: 0)` | `keepAlive.isActuallyPlaying == true`，看门狗稳定 | 绿点「后台保持正常 · 心跳 刚刚」 |
| `normal(restarts: n>0)` | 看门狗恢复过 n 次 | 绿点「后台保持正常 · 已恢复 n 次」 |
| `pipOnly` | 音频未在播，但画中画能维持 | 琥珀「仅画中画维持 · 锁屏后可能暂停」 |
| `disabled` | 用户关闭「锁屏与后台继续运行」 | 灰「锁屏后将暂停 · 已关闭」 |
| `interrupted` | 音频与画中画都没接住 | 红「后台保持已中断 · 正在尝试恢复」 |

> 卡面不显示「还剩多少」，也不显示 IP、SSID、文件名或接收端名称。仪表模式显示**型号**（如「极核 6.2 寸」）而不是 IP；浏览器模式显示接收端数量。

### 2.4 会话与 8 小时上限

Apple 文档：一个 Live Activity 最长活跃 **8 小时**，之后系统结束它并从灵动岛移除；锁屏上最多再保留 4 小时。CarWithin 的长途会话可能超过 8 小时，因此：

- 前 8 小时：卡面正常。
- 第 8 小时：系统结束活动；**会话本身不受影响**，主界面继续显示。
- 重新前台启动或用户主动重开会话时，才可能创建新活动；后台无法自行续期（`Activity.request` 要求前台）。
- 这不是可以绕过的限制，必须写进产品预期。

---

## 3. 端口（会话扩展）

```swift
enum SessionConnection: Int { case local, iPad, receiver }
enum SessionPhase: Int { case starting, waiting, running, reconnecting, interrupted, stopped }
enum SessionHealth: Int { case normal, pipOnly, interrupted, disabled }

struct SessionSnapshot {
    var sessionId: String
    var connection: SessionConnection
    var outputRaw: Int          // HeadUnitOutput 的原始值，适配层映射成「浏览器」「极核 6.2 寸」
    var phase: SessionPhase
    var health: SessionHealth
    var restarts: Int
    var clients: Int
    var startedAt: Date
    var updatedAt: Date
}

protocol SessionNotifier {
    func present(_ snapshot: SessionSnapshot)   // 开始 / 更新，幂等
    func end(_ summary: SessionSummary)         // 终态总结
    func dismiss()                              // 静默拆除：会话整体作废 / 调试重置，不留总结
}
```

- 端口只传枚举、计数、日期；**不传文案、IP、SSID、文件名、设备名**（I6）。
- `outputRaw` 让适配层把输出模式映射成展示名（「极核 6.2 寸」「浏览器」）；文案表在原生侧唯一实现（R-COPY-5）。
- `present` 幂等：同一快照重复调用不产生第二张卡；`end` 只生效一次（I5）。
- 所有平台调用吞异常、不阻塞会话（I1）；用户关闭实时活动或设备不支持时，`SessionNotifier` 降级为 `NoopSessionNotifier`，主界面不受影响（R-OWN-2 / R-CTR-1）。
- 节流：状态迁移（启动、模式变化、接收端变化、健康变化、停止）**强制**上报；其余最多 1 次/10 秒；心跳单独 60 秒一次。终态不节流。

---

## 4. 表面与视觉

### 4.1 锁屏卡

```text
[icon] CarWithin                              现在
CarPlay 运行中                          ⏱ 42:18
🌐 浏览器 · 2 个接收端
──────────────────────────────────────────────
● 后台保持正常                          心跳 刚刚
```

- 标题 ≤ 12 汉字；正文单行；不出现百分比、剩余时间、IP。
- 时长由 `Text(timerInterval:startedAt...now, countsDown: false)` 渲染，App 不需要每秒刷新。
- 健康行是唯一可信的「活着」信号；`心跳` 用 `Text(updatedAt, style: .relative)`，由系统随时间的推移变成「2 分钟前」。
- 启动中：`CarPlay 启动中` + `正在连接本机 CarPlay · 8 秒`，没有进度条。
- 停止：`CarPlay 已停止` + `运行 1:12:04 · 用户停止`，无进度条，10 秒后收起（R-IOS-3）。

### 4.2 灵动岛

- 紧凑态：模式图标 + 已运行时长（等宽数字）。时长由系统计时器渲染。
- 展开态：标题 + 模式 / 接收端 + 时长 + 心跳。禁止长文案与缩略图（R-IOS-9）。
- 极小态：模式图标 + 健康点（绿 / 琥珀 / 红）。
- 四种形态全部实现（R-IOS-7），纯色 + SF Symbols，不依赖网络图片（R-IOS-10）。

### 4.3 stale（心跳过期）

- 心跳 60 秒一次，每次带 `staleDate = now + 120`（`ActivityContent`，iOS 16.2+）。
- 120 秒没有新内容，系统把活动标记为 stale；**视图用 `context.isStale` 主动降饱和、变暗并改文案**，不假设系统会自动变暗。
- 过期文案：`CarPlay 可能已暂停` / `心跳已停止 · 2 分钟前`，点按回 App。
- 为什么用「可能」：后台更新本身可能延迟或失败（真机存在报告），过期只能证明「心跳没到」，不能断言会话已死。
- iOS 16.1 没有 `staleDate`：不做过期视觉，只显示绝对/相对心跳时间；这是已知降级。

### 4.4 开始与接管

- `Activity.request` 只在 App 前台、用户点「启动」后调用（R-IOS-1）；失败静默降级。
- App 重启后先 `Activity.activities.first` 接管同 `sessionId` 的活动（R-IOS-2）；没有对应会话则 `end` 残留活动。
- 会话之间不并行：会话停止后 10 秒再允许新活动，避免两张卡叠着。

---

## 5. 保活：实时活动能做什么、不能做什么

### 5.1 真实链路（已有实现，不是本次新增）

```text
启动 CarPlay ──▶ BackgroundKeepAlive（20 Hz ±2 LSB，volume 0.005）
                    ├── 2 秒看门狗：isActuallyPlaying == false → revive
                    ├── 音频中断 / 媒体服务重置 / 路由变化 → revive
                    └── 统计 restarts
              ──▶ 画中画（第二后台通道）
              ──▶ 蓝牙中央（BMS / 仪表蓝牙）
              ──▶ CarPlay 会话与本地网络输出
```

- 这就是「App 保活」的发动机。当前工作区代码已经是 20 Hz 微小波形（不是全零、不是 volume 0），并带看门狗与恢复计数。
- 实时活动不参与维持；它只是把 `isActuallyPlaying`、`restarts`、心跳暴露到锁屏。

### 5.2 实时活动做的三件事

1. **可见**：锁屏 / 灵动岛直接显示模式、阶段、接收端、后台健康，不用回 App。
2. **可验证**：60 秒心跳 + 120 秒 stale。心跳停止 → 卡面变暗；这是「后台是否还在跑」的唯一外部信号。
3. **可恢复**：点按活动回到 App；App 启动时校验会话与音频，必要时 `ensurePlaying()` 并更新状态。

### 5.3 它不能做的

- **不能提供后台执行时间**。Apple 的后台执行文档列出的后台模式（audio、location、voip、fetch 等）不包含 Live Activity；ActivityKit 也没有对应的后台模式。活动由系统渲染，应用仍会被挂起。
- **不能保证后台更新**。`activity.update` 在后台真机上有失败/延迟的报告；心跳因此只能作为「保守信号」。
- **不能超过 8 小时**。
- **不能在应用被挂起时自行恢复**；恢复必须等用户点按或系统再次唤醒。

参考：Apple [Displaying live data with Live Activities](https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities)（8 小时上限）、[Human Interface Guidelines · Live Activities](https://developer.apple.com/design/human-interface-guidelines/live-activities)、[Background execution sequence](https://developer.apple.com/documentation/uikit/about-the-background-execution-sequence)、Apple DTS 关于后台执行限制的[答复](https://developer.apple.com/forums/thread/807588)、后台更新失败报告 [FB11683922](https://developer.apple.com/forums/thread/717701)。

### 5.4 如果一定要「用系统 API 续命」

与「实时活动 + 后台存活」最相关的系统 API 是 CoreLocation 的 `CLBackgroundActivitySession`（iOS 17+）：它允许**已获得定位权限**的 App 在后台继续接收位置更新，并显示系统指示器。它不是通用保活 API，需要真实的定位用途、定位权限与额外电量；CarWithin 没有定位场景，**不建议**为了保活引入它。若产品坚持，必须单独评估权限文案、审核风险与耗电，不混进本设计。

### 5.5 真机验证（先验证，再承诺）

| 编号 | 问题 | 方法 | 通过标准 |
| --- | --- | --- | --- |
| G1 | 后台能否稳定写心跳？ | 启动会话 + 锁屏 30 分钟，每 60 秒更新活动并记录时间 | 音频在播时，心跳间隔没有 > 120 秒的空洞 |
| G2 | 活动是否延长存活？ | A：仅音频；B：音频 + 活动 + 心跳；各锁屏 2 小时，记录最后一条日志时间 / 挂起时间 | B 显著更久才可声称；否则不写进产品文案 |
| G3 | stale 是否按预期出现？ | 活动活跃时杀进程，等 120 秒 | 卡面变暗且显示「可能已暂停」 |
| G4 | 8 小时上限 | 文档 + 长会话观察（或测试替身） | 到点卡面消失，会话继续 |

> 在 G1/G2 没有结果前，本设计的任何文案都不承诺「实时活动能保活」。这是这次重设计的核心判断。

---

## 6. 文案（唯一常量表）

| 状态 | 标题 | 正文 | 折叠短文本 |
| --- | --- | --- | --- |
| 启动中 | CarPlay 启动中 | 正在连接本机 CarPlay · 8 秒 | 启动中 |
| 等待接收端 | CarPlay 运行中 | 浏览器 · 等待接收端 · 42:18 | 等待中 |
| 运行 · 浏览器 | CarPlay 运行中 | 浏览器 · 2 个接收端 · 42:18 | 42:18 |
| 运行 · 仪表 | CarPlay 运行中 | 极核 6.2 寸 · 已连接 · 1:12:04 | 1:12:04 |
| 重连中 | CarPlay 运行中 | 极核 6.2 寸 · 重连中（第 2 次）· 1:12:04 | 重连中 |
| 保活已恢复 | CarPlay 运行中 | 后台保持已恢复（第 2 次） | 已恢复 |
| 仅画中画 | CarPlay 运行中 | 仅画中画维持 · 锁屏后可能暂停 | 画中画 |
| 保活已关闭 | CarPlay 运行中 | 锁屏后将暂停 · 已关闭 | 将暂停 |
| 心跳过期 | CarPlay 可能已暂停 | 心跳已停止 · 2 分钟前 | 已暂停 |
| 已停止 | CarPlay 已停止 | 运行 1:12:04 · 用户停止 | 已停止 |

英文（同一骨架）：

| 状态 | Title | Body |
| --- | --- | --- |
| 启动中 | CarPlay starting | Connecting · 8 s |
| 等待接收端 | CarPlay running | Browser · waiting for receiver · 42:18 |
| 运行 · 浏览器 | CarPlay running | Browser · 2 receivers · 42:18 |
| 运行 · 仪表 | CarPlay running | Instrument · connected · 1:12:04 |
| 保活已恢复 | CarPlay running | Keep-alive resumed (2) |
| 心跳过期 | CarPlay may be paused | Heartbeat stopped · 2 min ago |
| 已停止 | CarPlay stopped | Ran 1:12:04 · stopped by user |

标题由**连接模式**决定，阶段进正文：本机 CarPlay →「CarPlay 运行中」；投送 iPad →「投送到 iPad」；接收其他设备 →「CarPlay 接收中」。输出方式只进副标题 / 模式行（浏览器 · N 个接收端、极核 6.2 寸 · 已连接），避免把「等待接收端」误读成整个会话停止。

规则：标题 ≤ 12 汉字 / 24 字符；正文单行；折叠 ≤ 7 字符；不出现文件名、IP、SSID、接收端名称、emoji、缩略图；不写「请稍候」「处理中…」；同一状态只有一种说法，集中在原生适配层（R-COPY-1…8 的会话化应用）。

---

## 7. 可用性与降级

| 环境 | 行为 |
| --- | --- |
| iOS 16.0 | 无 Live Activity；主界面状态照常 |
| iOS 16.1 iPhone | 锁屏卡 + 通知中心；无 staleDate（无过期变暗） |
| iOS 16.2+ | 锁屏卡 + stale 过期视觉 |
| 灵动岛机型 | 紧凑 / 展开 / 极小三种形态 |
| iPadOS 17+ | 锁屏卡；无灵动岛 |
| iPadOS 16.x | 无锁屏实时活动 → 仅主界面 |
| Mac Catalyst | Noop |
| 用户关闭实时活动 | 静默放弃，不重试、不弹窗；主界面照常 |
| 请求 / 更新失败 | 吞异常，会话继续（I1 / R-ERR-1） |

**主界面永远是真相来源**：实时活动是摘要，关闭它不影响 CarPlay、浏览器输出或保活。

---

## 8. 工程落点

### 8.1 会话状态源

- `ReceiverViewController` 已有 `running`、`statusLabel`、`outputMode`、`modeControl`、`keepAlive`、`pictureInPicture`；新增一个 `SessionActivityService` 观察这些状态，合成 `SessionSnapshot`。
- **不要解析 `statusLabel` 的中文字符串**：让输出层在「已连接 / 首帧 / 断开 / 重连」节点回调 `sessionPhaseDidChange`，否则文案一改阶段就断。
- 浏览器接收端数量：`VideoOutputServer` 增加 `onViewerCount: ((Int) -> Void)?`，在连接/断开时回调（当前只有日志与 `viewerCount` 私有属性）。
- 健康：`BackgroundKeepAlive.isActuallyPlaying`、`restarts`；画中画 `canKeepSessionInBackground`；开关状态。
- 心跳：会话运行期间每 60 秒一次；状态迁移即时上报。前台也保持一致，避免锁屏时看到过期心跳。
- 停止：`stop()` 路径 `end(summary)`；`deinit` / 进程退出无法保证，依赖 stale 兜底；下次启动清理残留活动。

### 8.2 预计改动文件

| 文件 | 改动 |
| --- | --- |
| `Sources/TDSCarKitCore/SessionSnapshot.swift` | 新增：模式 / 阶段 / 健康、终态分类、stale 阈值（纯逻辑可单测） |
| `App/SessionActivityService.swift` | 新增：状态合成、60 秒心跳、接管、end / dismiss |
| `App/SessionLiveActivity.swift` | 新增：`SessionNotifier`、`NoopSessionNotifier`、文案常量表、Activity 管理 |
| `App/Shared/SessionActivityAttributes.swift` | 新增：App + Widget Extension 共享 |
| `App/SessionLiveActivityWidget/…` | 新增：Widget Extension、锁屏卡、三形态、`context.isStale` 样式 |
| `App/VideoOutputServer.swift` | 改：暴露 `onViewerCount` |
| `App/ReceiverViewController.swift` | 改：开始 / 停止 / 模式切换 / 前后台 / 保活状态接入；`carwithin://session` 路由 |
| `App/BackgroundKeepAlive.swift` | 改：暴露 `restarts` 与最近恢复原因（已有日志） |
| `App/Info.plist` | 改：`NSSupportsLiveActivities`、URL scheme |
| `App/Localization/Localizable.xcstrings` | 改：会话五状态中英文案 |
| `TDSCarKit.xcodeproj/project.pbxproj` | 改：Extension target、共享文件 membership |
| `Tests/TDSCarKitCoreTests/SessionSnapshotTests.swift` | 新增：状态合成、终态、心跳节流、stale 阈值 |

### 8.3 设置与诊断

- 设置 →「后台与锁屏」增加「锁屏实时活动」开关（默认开）；关闭只影响表面，不影响保活（用户也可以在系统设置里关）。
- 「保活诊断」页显示：本次后台时长、最近心跳、最近恢复原因与次数、画中画状态、最近的挂起空档；供真机验证 G1/G2 与用户导出日志。

### 8.4 风险

- **Widget Extension 签名**：未签名 IPA + 自行签名分发时，扩展必须一并签名；否则活动静默不可用。先用最小 Activity 验证签名流程。
- **后台更新可靠性**：G1 未通过前，不把心跳当强断言；stale 文案用「可能」。
- **8 小时上限**：长会话的锁屏卡会消失，需要产品预期与设置页说明。
- **Xcode 工程**：单行对象的 `project.pbxproj`，新增 target 需手工核对 membership。

---

## 9. 测试矩阵

### 9.1 单元（纯逻辑 + Fake Notifier）

| 用例 | 断言 |
| --- | --- |
| 首次 `present` | 立即上报，不受节流 |
| 10 秒内连续变化 | 丢弃；迁移点强制 |
| 心跳 | 60 秒一次；前台变化不额外心跳 |
| 接收端 0→2→0 | `waiting` ↔ `running` 正确切换 |
| 健康 normal(2) | 文案显示「已恢复 2 次」，不是错误色 |
| 心跳停止 120 秒 | 标记 stale（模型层） |
| 重复 `end` | 只生效一次 |
| `dismiss` | 不发终态 |
| 重启接管 | 同 sessionId 不新建 |

### 9.2 真机

| 场景 | 期望 |
| --- | --- |
| iOS 16.0 | 无活动，主界面正常 |
| iOS 16.1 | 锁屏卡更新；无 stale 视觉 |
| iOS 16.2+ | 60 秒心跳；关屏后卡面新鲜 |
| 灵动岛 | 紧凑 / 展开 / 极小都有内容，时长不抖 |
| 关实时活动 | 静默降级 |
| 锁屏 30 分钟 | 心跳无 >120 秒空洞（G1） |
| 杀进程 | 120 秒后卡面变暗（G3） |
| 音频被抢 | 看门狗恢复；卡面「已恢复 N 次」 |
| 关闭后台保持 | 卡面「锁屏后将暂停」 |
| 8 小时长会话 | 卡面到点消失，会话继续（G4，可观察） |
| 连续两个会话 | 最多一个卡，10 秒宽限 |

---

## 10. 落地顺序

1. `SessionSnapshot` + 状态合成 + 单元测试（不接系统）。
2. `SessionNotifier` + `Noop` + 文案表；主界面接 Noop，先跑通状态显示。
3. 最小 Live Activity：前台启动 / 更新 / 结束 / 接管，锁屏 + 灵动岛；真机验证签名。
4. 心跳 + `staleDate` + `context.isStale`；跑 G1/G3。
5. 接 `VideoOutputServer` 接收端计数、模式切换、保活健康。
6. 设置开关、保活诊断页、深链回跳。
7. 真机矩阵 + G2 A/B；按结果决定是否宣称「延长存活」。

---

## 11. 待验收 / 待确认

1. **活动定位**：接受「仪表盘 + 心跳过期告警」，不把实时活动当续命手段（当前方案）？还是要先做 G2 真机 A/B 再定？
2. **心跳阈值**：60 秒心跳 / 120 秒 stale 是否合适？更频繁耗电且可能被降频，更慢发现不了挂起。
3. **8 小时上限**：接受第 8 小时卡面消失（会话继续），还是到 7 小时 50 分在 App 内提示？
4. **连接模式覆盖**：首版是否只做「本机 CarPlay」会话？「投送到 iPad」「接收其他设备」可复用同一契约，但需要各自的标题与阶段映射。

---

## 12. 与规范的关系

| 规范条目 | 本设计 | 说明 |
| --- | --- | --- |
| §1 无总数 → 不伪造百分比 | 只做状态、时长、心跳；无进度条 | 会话化应用 |
| I2 一个批次一个表面 | 一个会话一个活动；同 sessionId 接管 | 保留 |
| I6 端口不传文案 / 用户数据 | 只传枚举、计数、日期；IP / 名称不进端口 | 保留 |
| R-ARCH-1 只有三个动词 | `present` / `end` / `dismiss` | 会话语义的三动词 |
| R-ARCH-2 只收整数 | 会话需要模式 / 阶段 / 健康，扩展为小型值类型 | 有意偏离，见 §3 |
| R-COPY-1/2/5/6 | 标题 ≤ 12 字、正文单行、折叠 ≤ 7、失败红、单一文案表 | 保留 |
| R-IOS-2/3/5/7/8/10 | 接管、延迟收起、四形态、等宽数字、无网络图片 | 保留 |
| R-THR-1/4 强制点 | 启动 / 模式 / 接收端 / 健康变化 / 停止强制；终态不节流 | 保留，心跳另设 60 秒 |
| R-OWN-2 应用内独立可用 | 主界面永远显示真相 | 保留 |
| §6.4 ContentState 字段 | 增加 mode / phase / health / clients / 心跳 | 会话扩展，非进度批次 |

---

## 13. 归档

- v1「更新包下载 + 校验」批次设计：`docs/archive/update-batch-notification-design-v1.md`。该场景仍可复用同一套 Activity 基础设施，但它不是 CarWithin 的主场景，暂不在本期实现。
