# 三阳 哈士奇150 26款（SYM Husky 150 2026）适配说明

本分支为三阳哈士奇150 26款仪表增加 **iOS CarPlay** 与 **Android CarLife** 双端投屏适配，画布 `800×352`，走 Yunmo TCP/JPEG 协议。

## 1. 实车参数与协议证据

| 项目 | 值 | 来源 |
|---|---|---|
| 仪表热点 | `SmartWF-6ACC15`，密码 `12345678`，BSSID `88:56:A6:6A:CC:15` | 车机二维码 |
| 二维码原文 | `https://admin-tbox.xsmt.com/download.html?Wifi=SmartWF-6ACC15#12345678#8856A66ACC15&MachineID=8856A66ACC15&ProductID=0024` | 实拍解码 |
| 仪表 IP / 端口 | `192.168.4.1:8200`（手机侧 `192.168.4.2/24`，无默认网关） | 三阳 `com.sym.xcar.apk` 中 `com.yunmo.*` / `MapService.initDeviceConfig` / `AppDroid.initYMSDKDeviceConfig` |
| 画布 | `800 × 352` | `0xB0 [01 00 01]` 请求画布，仪表回 `0x32 / 0x33` |
| 帧格式 | `FE FE FE FE cmd hi lo (hi+lo) payload sum8` | APK 反汇编 + 实车抓包 |
| 投屏模式 | `0xA0 [06]` | 三阳实车不回 `A0/06` ACK，仅回画布尺寸并接收 `0x1D` JPEG |
| 视频帧 | `0x1D` + 40 字节头 + JPEG，仪表回 `cmd=a0 opcode=00` ACK | 实车验证 |

二维码只携带配网与设备标识（`Wifi=`、`MachineID=`、`ProductID=`），不含协议细节；密码采用 `Wifi=SSID#PASSWORD#BSSID` 双 `#` 结构，因此两端都补了双 `#` 解析。

## 2. 代码改动

### iOS（`App/`）

| 文件 | 改动 |
|---|---|
| `App/MotorcycleProfile.swift` | 新增 `.symHusky150_2026`，`transport = .yunmo`，名称「三阳 哈士奇150 26款」，CarPlay 声明画布 `800×352` |
| `App/MotorcycleOutput.swift` | `yunmoLooseConfirm` 放行 `.symHusky150_2026`（不依赖 `A0/06` ACK）；输出按 `800×352` 原生比例透传，避免拉伸、裁切与黑边 |
| `App/ReceiverViewController.swift` | 新增输出档位 `73`、菜单顺序、「三阳」品牌分组、二维码导入放行 |
| `App/EasyConnDiscovery.swift` | 二维码密码取第一个 `#` 与第二个 `#` 之间，兼容单 `#` |

### Android（`android/`）

| 文件 | 改动 |
|---|---|
| `StreamProfile.java` | `symHusky150_2026()` = `800×352 / 20fps / 1.5Mbps / Scale.FIT / JPEG q80 / YUNMO_TCP` |
| `InstrumentOutput.kt` | 新增 `SYM_HUSKY150_2026`，二维码导入放行 |
| `InstrumentQr.kt` | 双 `#` 密码解析 |
| `ConnectionGuide.kt` | 三阳连接引导与「仪表热点 192.168.4.1」提示 |
| `MainActivity.kt` | 「三阳」品牌分组；设置 → 导航新增「骑行导航」开关（`ride_nav`），联动「高德完整地图」 |

## 3. 构建

仓库已内置两条 GitHub Actions 工作流，推送到本分支或手动 `workflow_dispatch` 即可出包：

- `.github/workflows/build_sym_husky150_2026.yml`（`macos-15`）：自动从官方 unsigned IPA 提取 MFi 三件套 `certificate.p7b` / `leaf.cer` / `private.x963`，产出 `CarWithin-SYMHusky150-2026-unsigned.ipa`
- `.github/workflows/build_android.yml`（`ubuntu-latest`）：产出 `CarWithin-Android-SYMHusky150-2026.apk`

本地补丁：`sym_husky150_2026.patch` 为基于上游 `main` 的完整双端增量补丁；`build_sym_husky150_2026.sh` 为 macOS 本地一键编译脚本。

## 4. 装车步骤

### iOS

1. 用 TrollStore 安装 `CarWithin-SYMHusky150-2026-unsigned.ipa`
2. iPhone 连接仪表热点 `SmartWF-6ACC15`（密码 `12345678`），打开仪表手机互联/投屏页面，退出三阳原厂 App 投屏以释放 `8200` 端口
3. 启动 CarPlay，在 CarWithin 中选择「三阳 哈士奇150 26款」（或扫码导入车机二维码）
4. 摩托车导航：高德 CarPlay 扩展独立算路，需配合支持摩托车 CarPlay 的高德版本；在 iPhone 高德里选「摩托」开始导航

### Android

1. 安装 `CarWithin-Android-SYMHusky150-2026.apk`
2. 连 `SmartWF-6ACC15` 热点，设置 → 当前输出选「三阳 哈士奇150 26款」
3. 打开「骑行导航」开关并启动本机 CarLife，开关自动把手机高德完整地图送上仪表
4. 在高德里搜目的地，选「骑行 → 摩托车」开始导航（出行方式由手机高德执行，无需改高德 APK）

## 5. 回滚

卸载本适配包，重装官方 CarWithin 或上游原版；Android 的 `ride_nav` 偏好存在应用私有 SharedPreferences，卸载即清除。
