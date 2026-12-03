# CarWithin Android

**简体中文** · [English](README.en.md) · [CarWithin 项目首页](../README.md)

CarWithin 在同一台 Android 手机上接收系统 CarLife 画面，支持手机预览、触控回传和 Wi-Fi Direct 仪表投屏。

## 下载与安装

当前公开版本为 **1.0.7（构建 3）**。下载 APK 后在手机上打开并按系统提示安装。最低安装目标为 Android 8.0（API 26）。[下载 APK](https://github.com/xmz28/CarWithin/releases/download/android-v1.0.7/CarWithin-Android-1.0.7.apk) · [发布说明](https://github.com/xmz28/CarWithin/releases/tag/android-v1.0.7)

已安装公开 1.0.0 的用户可从「设置 → 关于 → 检查更新」获取 1.0.7，也可以下载本页 APK 直接覆盖安装。1.0.7 可以检查独立 Android Release 和含 Android 清单的双端 Release。点「下载 APK」会打开浏览器，再由 Android 确认安装。

同机 CarLife 需要本机车联组件提供 CarLife 服务端，支持以下三种方式（启动时自动识别，按 `OPPO Car+ > vivo Jovi InCar > 百度 CarLife+` 优先选用，也可在「设置 → 本机 CarLife」手动切换）：

- **OPPO Car+**：系统自带（`com.oplus.ocar`），无需额外安装，首版以此为测试环境。
- **vivo Jovi InCar**：系统自带（`com.vivo.carlauncher` + `com.baidu.carlife.vivo`），无需额外安装；连上任意蓝牙设备（如摩托车辆蓝牙或头盔耳机）后即可通过 WLAN 直连出原生 Jovi InCar 界面。
- **独立版百度 CarLife+**（通用 Android 手机适配）：安装官方独立版「[百度 CarLife+](https://mobile.baidu.com/item?pid=1486333)」（包名 `com.baidu.carlife`，已实测 `v8.9.5`），无需 Root、无需 ADB、不依赖蓝牙与厂商车联框架。

**说明**：同机运行 Jovi InCar / Car+ 时，系统音频可能会被 `REMOTE_SUBMIX` 路由拦截；本版已支持接收 CarLife 的媒体与导航语音（`MEDIA` / `TTS`）通道并显式路由至物理输出（蓝牙耳机/音响 > 有线/USB > 手机扬声器）。其他品牌手机自带车联仍需对应真机验证与适配。

## 开始使用

1. 打开手机 Wi-Fi，让仪表进入其投屏或导航互联模式。
2. 【OPPO / vivo 原生车联用户可跳过】其他 Android 手机（或希望免蓝牙使用）请先安装官方独立版 **百度 CarLife+**（`com.baidu.carlife`），手动打开一次并同意用户协议与必要权限。
3. 在 CarWithin 首页打开「当前输出」，选择仪表类型，扫描并连接自己的仪表。首次扫描按系统提示授予附近设备或位置权限。
4. 回首页确认卡片副标题已识别为「OPPO Car+」、「vivo Jovi InCar」或「百度 CarLife+」（如需切换，可在右上角「设置 → 本机 CarLife」选择），点「启动本机 CarLife」。
   - **OPPO Car+**：进入 Car+ 后可回 CarWithin 查看界面或切换全屏。
   - **vivo Jovi InCar**：确保手机已连接任意蓝牙设备且 WLAN 已开启。点启动后 CarWithin 会自动跳转到 vivo「WLAN 直连」页，点击一次 **「开始连接」**，连通后 CarWithin 会自动切回前台出画；若停留超过 10 秒才点「开始连接」，建议在系统「应用管理 → CarWithin → 权限」中允许 **「后台弹出界面」** 以保证自动切回（否则手动返回一次 CarWithin 即可）。已记住车辆蓝牙且端口仍在监听时会自动热重连，无需再次点击。
   - **百度 CarLife+**：CarWithin 会自动拉起百度 CarLife+，协商出画后尝试自动切回 CarWithin；停止后再次启动时，如本机端口仍在监听会直接热重连而不弹出 CarLife+ 界面。部分国产系统（例如 vivo OriginOS）首次拉起独立版 CarLife+ 时，系统可能弹出「使用智能车载 / 使用其他车载」选择框，请选择**「使用其他车载」**。
5. 应用会向已连接的仪表发送画面，后续启动也会尝试重连上次成功连接的仪表。无画面时，从「当前输出」先测试动态测试图。使用结束后，在首页停止 CarLife。

「设置 → 画面帧率」可选 20、25 或 30 FPS，用于本机 CarLife 和九号 5 寸。实际帧率取决于手机和仪表。其他仪表沿用各自的投屏预设。

在「输出设置 → 显示区域」可以按仪表型号调整四边留白、预览并恢复默认。

### 九号 4.3 寸蓝牙配对

1. 在「连接设置 → 输出设置」选择「九号 4.3 寸」，在「九号车辆配对」中扫描并选择自己的车辆。
2. 等到 App 提示「车机已就绪」，再短按一次 P 键。
3. 回首页启动本机 CarLife。仪表进入导航后，首次需要扫描并选择本车的 Wi-Fi 仪表。后续启动会尝试自动唤醒并使用已关联的仪表。若仪表已经连接，可在停止 CarLife 后手动关联。
4. 若切回九号出行后车辆密钥失效，可使用「重新配对（按 P 键）」。

九号 4.3 寸在收到本次会话的有效心跳后才开始发送画面。已建立的会话连续 4 秒无有效回应时结束投屏。

## 兼容性

| 设备或功能 | 验证范围 |
|---|---|
| OPPO PHB110，Android 16（OPPO Car+） | 已验证本机 CarLife 出画与触控 |
| 九号 KZ110 5 寸 | 已验证 OPPO 同机 CarLife 到仪表出画 |
| vivo X200 Pro mini（OriginOS 7，vivo Jovi InCar） | 已验证 WLAN 直连免热点出画、触控回传、全屏切换、自动回前台与媒体/导航音频输出 |
| vivo X200 Pro mini + 百度 CarLife+（v8.9.5） | 已验证本机 CarLife 出画、触控回传、全屏切换与热重连 |
| Samsung Galaxy Z Flip4（SM-F7210）+ 百度 CarLife+（v8.9.5） | 已验证本机 CarLife 出画（仪表投屏待该机实测） |
| 极核 6.2 寸（经极核 AE5i + vivo X200 Pro mini） | 已验证 vivo Jovi InCar 与百度 CarLife+ 两种模式投屏出画 |
| 其他 Android 手机 + 百度 CarLife+（`com.baidu.carlife`） | 原理通用，不同 ROM 的后台与关联启动策略待对应机型验证 |
| 九号 4.3 寸 | Redmi K30 5G（Android 13）与一台实车已验证配对、自动唤醒与投屏 |
| 九号 7 寸 | 实验模式，待对应仪表验证 |
| 台铃 4.3 寸 | 已接入协议预设，待 CarWithin 真机验证 |

## 从源码构建

复现公开 APK 时，从 `android-v1.0.7` 标签取得源码，再用 Android Studio 打开其中的 `android/`。需要 JDK 21 和 Android SDK 37。首次构建由 Gradle Wrapper 下载对应版本和依赖。 [对应源码](https://github.com/xmz28/CarWithin/tree/android-v1.0.7/android) · [源码 ZIP](https://github.com/xmz28/CarWithin/releases/download/android-v1.0.7/CarWithin-Android-1.0.7-source.zip)

```powershell
.\gradlew.bat testDebugUnitTest lintDebug assembleDebug
```

Linux 或 macOS 使用 ./gradlew，参数相同。Debug APK 位于 app/build/outputs/apk/debug/。正式发行包使用发布者自己的发行签名；应用版本和构建号定义在 app/build.gradle.kts。

代码按仓库的 [AGPL-3.0](../LICENSE) 发布。复用模块和第三方文本见 [Android 第三方声明](https://github.com/xmz28/CarWithin/blob/android-v1.0.7/android/THIRD_PARTY_NOTICES.md)。
