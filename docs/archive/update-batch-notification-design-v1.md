# CarWithin 实时通知设计 v1（更新下载批次 · 已归档）

> **已归档**：本文的「更新下载」批次设计已被 v2「会话状态与保活可见性」取代，保留作历史记录。
> 当前设计：`docs/session-live-activity-design.md`。

> 依据：[《实时通知设计规范（跨项目复用版）》](../../../../IEM/IEM_实时通知设计规范.md)（下称「规范」）。
> 原型：[锁屏与灵动岛](update-batch-prototype-v1/01-lock-and-island.png) · [应用内与文案](update-batch-prototype-v1/02-in-app-and-copy.png)（源文件为同目录 `.html`，改参数后可重渲染）
> 目标平台：iOS 16.1+（ActivityKit）。应用最低版本 iOS 16.0，低版本、Mac Catalyst、用户关闭实时活动时按规范 §13 走 Noop，静默降级。
> 状态：**设计稿，未实现**。验收通过后再按 §11 的清单落地。

---

## 0. 结论

1. 本 App 现在**只有一条流程**同时满足规范 §1 的三个条件（有总数、分钟级、用户会离开前台）：**更新包下载 + SHA-256 校验**。本设计只覆盖这一条批次。
2. 一个批次 = **一个** Live Activity 实例；锁屏、灵动岛、应用内共用同一快照函数与同一套文案。
3. 终态三分类（完成 / 部分失败 / 中断）按规范 §4.2 的优先级判定；完成态没有进度条，结束后 10 秒自动消失。
4. 真正需要改的工程点不是通知本身，而是把下载从**页面级临时 `URLSession`** 改为**后台 `URLSession` + app 级批次服务**。否则一退出页面（现有 `onDisappear { cancel() }`）或锁屏被挂起，进度通知没有可显示的内容。
5. **CarPlay 会话状态不进实时活动**：它没有总数、启动后长期不结束，只能伪造进度。若需要「锁屏显示后台保持是否正常」，应另立一个状态型契约（无百分比），不套用本规范的进度端口。

---

## 1. 适用判定（规范 §1）

| 场景 | 有总数 | 会离开前台 | 结论 | 表面 |
| --- | --- | --- | --- | --- |
| 更新包下载 + 校验 | 2 步（固定） | 是，锁屏/切后台后继续 | **纳入** | Live Activity + 应用内 |
| 启动 CarPlay / 等待首帧 | 无，阶段时长不可预测 | 是 | 不纳入 | 仅应用内状态文案 |
| 检查更新（网络请求） | 无 | 否，秒级 | 不通知 | 应用内 |
| 导出诊断日志 / BMS CSV、JSON | 无（体积小，120 个区间） | 否 | 不通知 | 应用内提示 |
| 仪表连接重试 | 无（次数不定） | 是 | 不纳入 | 应用内状态文案 |

判定口径：**用户离开 App 后，是否仍需要一个「现在到哪了」的可信可见性？** 更新下载是「是」，其余是「否」或「只能表达在跑」。

---

## 2. 批次模型

- 触发：设置 → 关于 → 版本详情 →「下载此版本」。
- 批次标识：`batchId = UUID().uuidString`（写入 Activity attributes），同一批次固定不变。
- 任务（分母固定为 2，开始后不抖动）：

| # | 任务 | 进度来源 | 完成条件 |
| --- | --- | --- | --- |
| 1 | 下载 IPA | 后台 `URLSessionDownloadTask` 的 `totalBytesWritten / totalBytesExpectedToWrite` | 文件落盘 |
| 2 | 校验与转存 | SHA-256 按 1 MB 分块读取的 `hashedBytes / totalBytes` | 长度、ZIP 头、SHA-256 均通过并移动到缓存目录 |

- 用户取消下载 / 批次整体作废 → `cancel()`，不留总结（规范 R-ARCH-3）。
- 页面销毁**不**取消批次：批次归 `UpdateDownloadService`（app 级单例）所有，页面只是观察者。规范 R-LIFE-4 的「业务容器」在本项目里是服务，不是页面。
- 保留现有 `canDownload` 限制（CarPlay 运行中不开始下载），本次不放宽。

### 2.1 数据契约（规范 §3.2）

| 字段 | 类型 | 取值 | 含义 |
| --- | --- | --- | --- |
| `completed` | Int | `0…2` | 已完成并落盘/校验通过的任务数 |
| `failed` | Int | `0…2` | 已确定失败且不再重试的任务数（用户取消不算失败） |
| `total` | Int | 固定 `2` | 分母 |
| `percent` | Int | `0…100` | 含进行中任务分片的总进度，四舍五入 |

- 快照公式（唯一实现，放 `Sources/TDSCarKitCore/UpdateBatchState.swift`，便于单测）：

```swift
percent = round((completed + failed + Σ activeFraction) / total × 100).clamped(to: 0...100)
```

- 终态重算：`round((completed + failed) / total × 100)`，不使用最后一条进行中快照（R-SNAP-3）。
- `total == 0` 直接不上报；同一批次 `percent` 单调不减（R-SNAP-9）。
- 分片只来自「当前任务」，下载分片与校验分片不会同时累加。

### 2.2 端口（规范 §3.1 / §3.3 的 Swift 映射）

本项目是原生 Swift，不需要 Flutter MethodChannel；端口就是 app 内部协议，三动词、只收整数：

```swift
protocol JobNotifier {
    func showProgress(completed: Int, total: Int, percent: Int, failed: Int)
    func complete(completed: Int, total: Int, failed: Int)
    func cancel()
}

struct NoopNotifier: JobNotifier { /* 全部空实现；Catalyst、iOS 16.0、测试默认使用 */ }
```

- 端口永不抛错、永不 `await`、永不阻塞下载队列（I1 / R-ERR-1）。
- 业务层只传 4 个整数，不传文案、文件名、缩略图（I6 / R-ARCH-2）。
- 平台不支持、用户关闭实时活动、请求失败，一律当作「已接受或已明确忽略」，不重试、不弹窗（R-CTR-1 / R-ERR-6）。

---

## 3. 状态机

```text
  idle ──开始下载──▶ ongoing(0/2) ──下载完成──▶ ongoing(1/2)
                        │                         │
                        │                         ├─ 校验通过 ──▶ terminal: COMPLETE
                        │                         ├─ 校验失败 ──▶ terminal: PARTIAL
                        │                         └─ 进程/网络中断 ─▶ terminal: INTERRUPTED
                        ├─ 下载失败 ────────────────────────────▶ INTERRUPTED（还有未处理项）
                        └─ 用户取消 ──▶ cancel() ──▶ 收起表面，无总结
```

终态判定（优先级不可颠倒，R-LIFE-1）：

| 优先级 | 条件 | 语义 | 文案骨架 |
| --- | --- | --- | --- |
| 1 | `completed + failed < total` | INTERRUPTED | 更新已中断 · 已完成 X/2 步（有失败时补「失败 F 步」） |
| 2 | `failed > 0` | PARTIAL | 更新校验失败 · 完成 1/2 步，失败 1 步 |
| 3 | 其余 | COMPLETE | 更新包已就绪 · 2/2 步完成，校验通过 |

- 停顿点：下载中百分比停在 42% 不代表失败；只有到达终态才收起表面。
- 批次间宽限 0.8 s（R-IOS-4 / R-ERR-5），新批次复用同一活动身份，不并行开第二个活动。
- 终态只上报一次，重复调用幂等（I5）；终态后重置节流计时器与任务集合，下一批次从零开始（R-LIFE-5）。
- 进程被系统回收后重启：先 `Activity.activities.first` 接管残留活动，再按服务的当前批次状态重放最新快照（R-IOS-2 / R-ERR-3）；没有对应批次时 `end` 掉残留活动。

---

## 4. 文案（唯一常量表）

| 状态 | 标题 | 正文 | 折叠短文本 | 对应端口值 |
| --- | --- | --- | --- | --- |
| 下载中 | 正在下载更新 | 第 1/2 步 · 42% | `42%` | 0/2 · 42 |
| 校验中 | 正在校验更新包 | 第 2/2 步 · 88% | `88%` | 1/2 · 88 |
| 完成 | 更新包已就绪 | 2/2 步完成 · 校验通过 | `2/2` | 2/2 · 100 |
| 部分失败 | 更新校验失败 | 完成 1/2 步 · 失败 1 步 | `1/2` | 1/2 · 100 |
| 中断 | 更新已中断 | 已完成 1/2 步 | `1/2` | 1/2 · 50 |

英文（同一骨架，供 `Localizable.xcstrings` 使用）：

| 状态 | Title | Body |
| --- | --- | --- |
| 下载中 | Downloading update | Step 1 of 2 · 42% |
| 校验中 | Verifying update | Step 2 of 2 · 88% |
| 完成 | Update ready | 2 of 2 steps done · Verified |
| 部分失败 | Verification failed | 1 of 2 steps done · 1 failed |
| 中断 | Update interrupted | 1 of 2 steps done |

规则：

- 文案只在**原生适配层一个常量表**里，页面、锁屏、灵动岛共用（R-COPY-5）；状态文案由原生从计数推导（Widget 进程读不到业务层）。
- 标题 ≤ 12 汉字 / 24 字符；正文单行且同时含计数与百分比或结果（R-COPY-1）。
- 折叠短文本 ≤ 7 字符，在代码里截断，不指望系统（R-COPY-2）。
- 不出现文件名、emoji、缩略图（R-COPY-3）；不写「请稍候」「处理中…」（R-COPY-4）。
- 百分比整数 + `%`，计数 `X/N`；失败数单独成句并标红（R-COPY-6）。深色锁屏用 `#FF5A50` 提亮，应用内用 `#DC2626`。
- 品牌名只在 `subText` / 活动头部，不进标题（R-COPY-7）。
- 完成态无进度条（R-COPY-8）。
- 中断态用**阶段中立**的标题「更新已中断」：下载中断（已完成 0/2）和校验中断（已完成 1/2）共用一句，避免出现「下载已中断」但下载其实已经完成的自相矛盾。若 `failed > 0`，在正文末尾以红色补「失败 F 步」。

> 说明：「更新校验失败」这一标题只在「下载完成后校验失败」时出现。当前实现里只有校验阶段可能失败且批次继续到终态；下载失败会留下未处理项，按 R-LIFE-1 归为**中断**，正文里带红色失败数。

### 4.1 进行中状态如何从计数推导（保持端口无文案）

```text
status = completed == 0 ? "下载中" : "校验中"
step   = min(completed + 1, total)
subtitle = "第 \(step)/\(total) 步 · \(percent)%"

// 终态标题：COMPLETE / PARTIAL / INTERRUPTED 三种固定文案；
// INTERRUPTED 保持阶段中立，不在标题里写"下载"或"校验"。
```

终态由 `(completed, failed, total)` 三分类决定，与上面 §3 的表一致。

---

## 5. 系统表面

### 5.1 实时活动数据

```swift
struct UpdateActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var completed: Int
        var total: Int
        var failed: Int
        var percent: Int
        var status: String        // 原生生成的五种状态之一
        var updatedAt: Date       // 新鲜度/调试
    }
    var batchId: String
}
```

- 只放值类型，`Codable + Hashable`；attributes 与 ContentState 放在**同一份共享文件**，同时加入 App 与 Widget Extension 两个 target（R-IOS-6）。
- 不引入推送更新（`pushType: nil`），本地任务用本地更新即可（R-IOS-5）。

### 5.2 四种形态

- 锁屏卡：图标 + 品牌行 + 标题 + 「第 X/2 步 · P%」+ 进度条；终态换成勾选/警告/暂停图标与结论，无进度条。
- 灵动岛紧凑态：左侧图标，右侧整数百分比（`.monospacedDigit()`）。
- 灵动岛展开态：图标 + 标题 + 大号百分比 + 进度条 + 步数；禁止长文案与缩略图（R-IOS-9）。
- 极小态：进度环 + 整数；终态换图标（R-IOS-7）。
- 纯色 + SF Symbols，不依赖网络图片（R-IOS-10）。
- 终态 `end(dismissalPolicy: .after(Date() + 10))`，让用户看到结果（R-IOS-3）。
- 不声明 `NSSupportsLiveActivitiesFrequentUpdates`：1 秒一次的常规更新在默认预算内，不为进度通知申请高频通道。

### 5.3 点按行为

- 活动 `widgetURL("carwithin://update?tag=<tag>")`；需要在 `Info.plist` 新增 `CFBundleURLTypes`（scheme `carwithin`），在 `SceneDelegate`/`ReceiverViewController` 路由到版本详情页。
- 不在活动里放按钮：取消/重试都回到 App 完成，避免与三动词端口打架（可选未来项，非本次）。

---

## 6. 工程落点

### 6.1 下载改为后台会话（真正的功能改动）

- `ReleaseDownload` 的 `URLSessionConfiguration.ephemeral` → `background(withIdentifier: "com.hanlinzhou.SameDeviceCarPlayPoC.update-download")`。
- 在 `AppDelegate.didFinishLaunching` 里尽早创建后台 session 并设置 delegate，保证 App 被系统回收后仍能收到事件。
- 实现 `application(_:handleEventsForBackgroundURLSession:completionHandler:)`，保存 completion handler，在 `urlSessionDidFinishEvents` 里调用。
- `ReleaseDownloadView.onDisappear { download.cancel() }` 删除；页面离开只停止观察。用户点「取消下载」才调用 `cancel()` 并 `Activity.end(nil)`。
- 下载失败保存 `resumeData`，重试时 `downloadTask(withResumeData:)`；批次进入 INTERRUPTED 后用户点按通知回到 App 继续。
- 下载完成后的校验、移动文件在后台线程执行，按字节回报第二阶段的进度；完成后清理 `Caches/ReleaseDownloads` 的旧目录。

### 6.2 实时活动

- 新增 Widget Extension target（iOS 16.1+，不含 Catalyst），`Info.plist` 主 App 增加 `NSSupportsLiveActivities = true`。
- `UpdateLiveActivityNotifier` 负责 `Activity.request` / `update` / `end`、1 秒节流与强制点、接管与清理。
- 节流在原生侧（R-THR-2）：距上次 `update` < 1 s 丢弃；批次开始、任务切换、终态**强制**并重置计时器（R-THR-1 / R-THR-4）。
- 可用性门禁：`if #available(iOS 16.1, *)`、`#if !targetEnvironment(macCatalyst)`、`ActivityAuthorizationInfo().areActivitiesEnabled`。任一不满足 → Noop，不重试（R-ERR-6）。
- `Activity.request` 只在 App 前台开始下载时调用（R-IOS-1）；后续更新由后台 URLSession 代理驱动（R-IOS-11 / R-OWN-3）。
- 活动管理类加锁或 `@MainActor`，避免后台队列与主线程同时更新；同一批次只有一个驱动者（R-OWN-1）。

### 6.3 预计改动文件

| 文件 | 改动 |
| --- | --- |
| `Sources/TDSCarKitCore/UpdateBatchState.swift` | 新增：快照、终态分类、节流纯逻辑（可单测） |
| `App/UpdateDownloadService.swift` | 新增：后台会话、批次所有权、任务/失败/resumeData |
| `App/UpdateLiveActivity.swift` | 新增：`JobNotifier`、Activity 管理、文案常量表 |
| `App/Shared/UpdateActivityAttributes.swift` | 新增：App + Extension 共享 |
| `App/UpdateLiveActivityWidget/…` | 新增：Widget Extension target、四形态视图、Info.plist |
| `App/AppReleaseViews.swift` | 改：页面改为观察服务，删除页面级取消 |
| `App/AppDelegate.swift` | 改：后台会话事件与 completion handler |
| `App/ReceiverViewController.swift` | 改：`carwithin://update` 路由 |
| `App/Info.plist` | 改：`NSSupportsLiveActivities`、URL scheme |
| `App/Localization/Localizable.xcstrings` | 改：五状态中英文案 |
| `TDSCarKit.xcodeproj/project.pbxproj` | 改：Extension target、共享文件 membership |
| `Tests/TDSCarKitCoreTests/UpdateBatchTests.swift` | 新增：规范 §12.1 的单元用例 |

### 6.4 工程前置风险（需要先验证）

- 实时活动依赖 Widget Extension。本项目以**未签名 IPA + 用户自行签名**分发，签名工具必须一并签名内嵌扩展；如果扩展被剥离或 entitlement 不匹配，活动会静默不可用。建议在真机 + 你的签名流程上先做一个最小 Activity 验证，再进入完整实现。
- Xcode 工程文件是单行对象的自定义排版，新增 target 需要手工核对 build settings 与文件 membership；预计是本项改动里最容易出错的一步。
- 现有 `canDownload` 要求 CarPlay 停止且 App 活跃；这意味着下载批次只在「不投屏」时存在。如果后续希望投屏时也能更新，需要先评估带宽/CPU，再放宽本限制。

---

## 7. 可用性与降级

| 环境 | 行为 |
| --- | --- |
| iOS 16.0 | 无实时活动；下载与校验照常，应用内进度可用 |
| iOS 16.1 iPhone（无灵动岛） | 锁屏卡 + 通知中心；无灵动岛形态 |
| iPhone 14 Pro 及以后 / iOS 16.1+ | 锁屏卡 + 紧凑 / 展开 / 极小三种形态 |
| iPadOS 17+ | 锁屏卡；无灵动岛 |
| iPadOS 16.x | 无锁屏实时活动（系统能力限制）→ 仅应用内 |
| Mac Catalyst | Noop（不编译/不启用 Activity 表面） |
| 用户关闭 App 的实时活动 | 静默放弃，不重试、不弹窗；应用内进度不受影响 |
| 通知/实时活动请求失败 | 吞掉异常，批次继续（R-ERR-1） |

**降级不是静默失败**：应用内版本更新页始终显示同一快照与取消按钮（R-OWN-2）。

---

## 8. 测试矩阵（规范 §12 的裁剪版）

### 8.1 单元（`UpdateBatchState` + Fake Notifier）

| 用例 | 断言 |
| --- | --- |
| 首次上报 | 立即调用，不等节流 |
| 1 s 内第二次 | 丢弃 |
| 任务切换 / 终态 | 绕过节流并重置计时器 |
| 终态 | `complete` 恰好一次，后续上报忽略 |
| 取消 | `cancel` 恰好一次，不发终态 |
| 批次重启 | `finished` 复位，`total` 为新值 |
| 百分比单调 | 随机分片序列下不下降 |
| 边界 | `total = 0` 不上报；`percent` 恒在 0…100 |
| 终态分类 | 三行判定全覆盖，含「下载失败但有未处理项」→ INTERRUPTED |
| 进行中分片 | 一次只跑一个任务时分片仍计入 |

### 8.2 平台/真机

| 场景 | 期望 |
| --- | --- |
| iOS 16.0 | 无活动、无崩溃、下载成功 |
| iOS 16.1 无灵动岛 | 锁屏卡更新，不堆叠 |
| iOS 17 + 灵动岛 | 紧凑/展开/极小都有内容；数字不抖 |
| 关闭实时活动 | 静默降级，应用内进度正常 |
| 下载中杀掉 App 再打开 | 只有一个活动，接管后继续更新 |
| 锁定屏幕等待完成 | 锁屏出现「已就绪」，10 s 后消失 |
| 网络中断 → 重试 | INTERRUPTED → 点按回到 App → resumeData 继续 |
| 连续两次下载 | 最多一个表面，批次间不闪烁 |
| 完成/失败后点按 | 打开版本详情页，停在对应版本 |
| 对比页面与锁屏 | 同一时刻数字一致，最多差一个节流窗口 |

---

## 9. 落地顺序（对应规范 §11）

1. `UpdateBatchState` + 单元测试（先让计数、终态分类、节流可断言）。
2. `JobNotifier` + `NoopNotifier` + 文案常量表；页面先接 Noop，确认 UI 与文案。
3. 后台 `URLSession` + `UpdateDownloadService` + AppDelegate 事件；先验证「锁屏继续下载、杀进程后重启恢复」。
4. Widget Extension + 共享 attributes + `Info.plist`；先在真机验证最小 Activity（含签名流程）。
5. 接实时活动：request / update / 终态 / 接管 / 节流；补设备矩阵。
6. 深链与终态回跳；清理缓存与残留活动。
7. 跑 §8 矩阵，对照附图与验收硬指标打勾。

---

## 10. 待验收 / 待确认

1. **批次粒度**：按「下载 + 校验」两步（当前方案）还是只算下载一步？两步能区分「下载完成但校验失败」。
2. **范围**：本期是否只做更新下载？CarPlay 会话状态（无总数）建议另立状态型契约，不塞进本规范。
3. **失败红**：深色锁屏是否接受 `#FF5A50` 提亮（应用内仍 `#DC2626`）？
4. **签名前置**：是否先做一个最小实时活动真机验证，再开始完整实现？

---

## 附：与规范的差异及理由

| 规范条目 | 本设计的处理 | 理由 |
| --- | --- | --- |
| R-LIFE-4「容器销毁必须 cancel」 | 页面销毁不 cancel，服务销毁才 cancel | 批次所有权在 app 级下载服务；页面只是观察者。若页面销毁就 cancel，锁屏继续下载不可能成立。 |
| 规范 §6.1「进行中不可划掉」 | iOS 无等价强制手段 | `setOngoing` 是 Android 概念；iOS 用固定活动实例 + 接管保证不堆叠，不宣称不可划掉。 |
| 规范 §7 失败色 `#DC2626` | 深色锁屏提亮为 `#FF5A50` | 深色半透明卡片上 `#DC2626` 对比度不足；色相与语义不变，应用内仍用规范色。 |
| 规范 §6.4 ContentState 的 `status` | 由原生从计数推导，不增加端口字段 | 保持端口只有整数（I6）；五状态可由 `completed` 与终态分类唯一确定。 |
| 规范 §3.3 跨端通道 | 原生 Swift 协议替代 MethodChannel | 本项目无 Flutter 层；端口三动词、整数契约、Noop 降级均保留。 |
