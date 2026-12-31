package com.example.carwithin

import android.bluetooth.BluetoothDevice
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Build

/**
 * 「自动连接」的启动入口。
 *
 * 原来 ProjectionService 只有 App 前台 bindService 一条入口（AndroidManifest 里也没有任何接收器），
 * 所以手机重启、App 被划掉、系统清理之后，上车不会有任何东西把服务拉起来——用户看到的
 * 就是「必须自己打开 App 点一下连接」。12-31 日志 17:37:16 才有第一条「P2P 可用」，
 * 前面整车时间一条日志都没有，就是这个原因。
 *
 * 这里只做两件事：开机/覆盖安装后按记住的车型恢复；仪表蓝牙 ACL 连上时唤醒服务。
 * 两条路都先核对「该车型的自动开关是开的」且「蓝牙地址就是已绑定的那台」，
 * 绝不因为别的蓝牙设备连上而启动（PR #436 review 第 3 点：只管用户开启并绑定的车型）。
 */
class AutoStartReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        val settings = context.getSharedPreferences("projection", Context.MODE_PRIVATE)
        val modelName = settings.getString("model", null) ?: return
        val model = if (modelName == "PHONE") InstrumentModel.BROWSER
        else InstrumentModel.entries.find { it.name == modelName }
        if (model == null) return
        if (!(model.canProbe || model.usesEasyConnBle || model.usesThinkerRide)) return
        // 用户自己关掉自动连接、或还没选车型：一律不拉起。
        if (!settings.getBoolean("auto_start_" + model.name, false)) return

        if (action == BluetoothDevice.ACTION_ACL_CONNECTED) {
            @Suppress("DEPRECATION")
            val device = intent.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE)
            val address = device?.address ?: return
            if (!isBoundDevice(settings, model, address)) return
        } else if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED &&
            action != "android.intent.action.QUICKBOOT_POWERON") {
            return
        }

        val service = Intent(context, ProjectionService::class.java).setAction(ProjectionService.START_AUTO)
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(service)
            else context.startService(service)
        }
    }

    private fun isBoundDevice(settings: SharedPreferences, model: InstrumentModel, address: String): Boolean {
        val keys = buildList {
            if (model.usesEasyConnBle) add(model.easyConnBleKey + "_address")
            if (model.usesThinkerRide) add(model.thinkerRideKey + "_address")
        }
        return keys.any { key -> settings.getString(key, null)?.equals(address, ignoreCase = true) == true }
    }
}
