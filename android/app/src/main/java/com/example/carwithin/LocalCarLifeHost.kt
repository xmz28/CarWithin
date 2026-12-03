package com.example.carwithin

import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build

internal enum class LocalCarLifeHost(val title: String) {
    OPPO("OPPO Car+"),
    VIVO_JOVI("vivo Jovi InCar"),
    BAIDU_CARLIFE("百度 CarLife+"),
    UNKNOWN("系统车联");

    val delaysLaunchForWarmReconnect: Boolean
        get() = this == BAIDU_CARLIFE || this == VIVO_JOVI

    val bringsSelfToFrontOnConnected: Boolean
        get() = this == VIVO_JOVI

    val bringsSelfToFrontOnVideoInit: Boolean
        get() = this == BAIDU_CARLIFE || this == VIVO_JOVI

    val connectTimeoutMs: Long
        get() = if (this == VIVO_JOVI) 60_000L else 45_000L

    val firstFrameTimeoutMs: Long
        get() = if (this == VIVO_JOVI) 90_000L else 75_000L

    fun isAvailable(isInstalled: (String) -> Boolean): Boolean = when (this) {
        OPPO -> isInstalled(OPPO_CAR_PLUS_PACKAGE)
        VIVO_JOVI -> isInstalled(VIVO_CAR_LAUNCHER_PACKAGE) && isInstalled(VIVO_CARLIFE_PACKAGE)
        BAIDU_CARLIFE -> isInstalled(BAIDU_CARLIFE_PACKAGE)
        UNKNOWN -> false
    }

    fun launch(activity: Activity?, appContext: Context, onLog: (String) -> Unit) {
        val launcher = activity ?: appContext
        val startAction: (String) -> Boolean = { action ->
            val intent = Intent(action).apply {
                if (activity == null) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            runCatching { launcher.startActivity(intent) }.isSuccess
        }
        val startComponent: (String, String) -> Boolean = { pkg, cls ->
            val intent = Intent().setComponent(ComponentName(pkg, cls)).apply {
                if (activity == null) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            runCatching { launcher.startActivity(intent) }.isSuccess
        }
        val startPackage: (String) -> Boolean = { pkg ->
            val intent = launcher.packageManager.getLaunchIntentForPackage(pkg)?.apply {
                if (activity == null) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            intent != null && runCatching { launcher.startActivity(intent) }.isSuccess
        }
        launchWith(startAction, startComponent, startPackage, onLog)
    }

    internal fun launchWith(
        startAction: (action: String) -> Boolean = { false },
        startComponent: (packageName: String, activityName: String) -> Boolean,
        startPackage: (packageName: String) -> Boolean,
        onLog: (String) -> Unit,
    ) {
        when (this) {
            OPPO -> {
                if (startComponent(OPPO_CAR_PLUS_PACKAGE, OPPO_CARLIFE_ACTIVITY)) return
                if (startPackage(OPPO_CAR_PLUS_PACKAGE)) {
                    onLog("已打开 OPPO Car+，请进入 CarLife 连接界面")
                } else {
                    onLog("无法直接打开 OPPO Car+，请从系统车联界面手动进入 CarLife")
                }
            }
            VIVO_JOVI -> {
                if (startAction(VIVO_CARLIFE_WLAN_ACTION) ||
                    startComponent(VIVO_CAR_LAUNCHER_PACKAGE, VIVO_CARLIFE_WLAN_ACTIVITY)
                ) {
                    onLog("已打开 vivo Jovi InCar WLAN 直连页，请确认已连蓝牙后点击「开始连接」")
                    return
                }
                if (startAction(VIVO_CARLIFE_WIRELESS_ACTION)) {
                    onLog("已打开 vivo Jovi InCar 无线连接页，请点击「开始连接」")
                } else {
                    onLog("无法直接打开 vivo Jovi InCar，请在「设置 → 更多连接 → 智能车载 → 连接车辆 → 无线连接」手动开始连接")
                }
            }
            BAIDU_CARLIFE -> {
                if (startComponent(BAIDU_CARLIFE_PACKAGE, BAIDU_CARLIFE_ACTIVITY)) {
                    onLog("已打开百度 CarLife+，等待本机端口连接")
                    return
                }
                if (startPackage(BAIDU_CARLIFE_PACKAGE)) {
                    onLog("已打开百度 CarLife+，等待本机端口连接")
                } else {
                    onLog("无法直接打开百度 CarLife+，请手动打开后返回 CarWithin")
                }
            }
            UNKNOWN -> {
                onLog("未检测到已适配的本机 CarLife 组件，请安装「百度 CarLife+」或从系统车联界面手动进入 CarLife")
            }
        }
    }

    companion object {
        const val OPPO_CAR_PLUS_PACKAGE = "com.oplus.ocar"
        const val OPPO_CARLIFE_ACTIVITY = "$OPPO_CAR_PLUS_PACKAGE.CarlifeActivity"

        const val VIVO_CAR_LAUNCHER_PACKAGE = "com.vivo.carlauncher"
        const val VIVO_CARLIFE_PACKAGE = "com.baidu.carlife.vivo"
        const val VIVO_CARLIFE_WLAN_ACTION = "vivo.carlauncher.intent.action.CARLIFE_WLAN"
        const val VIVO_CARLIFE_WIRELESS_ACTION = "vivo.carlauncher.intent.action.WIRELESS_CONNECT_GUIDE"
        const val VIVO_CARLIFE_WLAN_ACTIVITY =
            "com.vivo.connectguide.activity.connect.CarLifeWlanConnectActivity"

        const val BAIDU_CARLIFE_PACKAGE = "com.baidu.carlife"
        const val BAIDU_CARLIFE_ACTIVITY = "$BAIDU_CARLIFE_PACKAGE.CarlifeActivity"

        private val DETECTION_ORDER = listOf(OPPO, VIVO_JOVI, BAIDU_CARLIFE)

        fun detect(context: Context): LocalCarLifeHost = detect { pkg ->
            isPackageInstalled(context.packageManager, pkg)
        }

        fun detectAll(context: Context): List<LocalCarLifeHost> = detectAll { pkg ->
            isPackageInstalled(context.packageManager, pkg)
        }

        fun resolve(context: Context, preferred: LocalCarLifeHost?): LocalCarLifeHost = resolve(preferred) { pkg ->
            isPackageInstalled(context.packageManager, pkg)
        }

        internal fun detect(isInstalled: (String) -> Boolean): LocalCarLifeHost =
            DETECTION_ORDER.firstOrNull { it.isAvailable(isInstalled) } ?: UNKNOWN

        internal fun detectAll(isInstalled: (String) -> Boolean): List<LocalCarLifeHost> =
            DETECTION_ORDER.filter { it.isAvailable(isInstalled) }

        internal fun resolve(
            preferred: LocalCarLifeHost?,
            isInstalled: (String) -> Boolean,
        ): LocalCarLifeHost {
            if (preferred != null && preferred != UNKNOWN && preferred.isAvailable(isInstalled)) {
                return preferred
            }
            return detect(isInstalled)
        }

        private fun isPackageInstalled(packageManager: PackageManager, packageName: String): Boolean =
            runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
                } else {
                    @Suppress("DEPRECATION")
                    packageManager.getPackageInfo(packageName, 0)
                }
            }.isSuccess
    }
}
