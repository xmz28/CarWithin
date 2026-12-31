// SPDX-License-Identifier: AGPL-3.0-only
package com.example.carwithin

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkInfo
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pGroup
import android.net.wifi.p2p.WifiP2pManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.security.SecureRandom
import java.util.ArrayDeque
import java.util.Collections
import java.util.UUID

/**
 * BLE provisioning + phone-hosted Wi-Fi Direct Group Owner link for EasyConn / CarbitLink
 * motorcycle dashboards (e.g., KOVE 450RR Man Island 1st gen, KY055D46 / channel 21318).
 */
@SuppressLint("MissingPermission")
internal class EasyConnBleLink(
    private val context: Context,
    private val device: Device,
    private val phoneId: String,
    private val model: InstrumentModel,
    private val onStatus: (String, Boolean) -> Unit,
    private val onLog: (String) -> Unit,
    private val onRoute: (P2pController.Route) -> Unit,
    private val onFailed: (String) -> Unit,
    /**
     * true = 上一次会话是因为「本机到仪表的 P2P 路由丢了」（No route to host）而死的，
     * 这时候旧组一定不能用，不要再赌沿用，直接拆组重建。
     */
    private val forceRebuild: Boolean = false,
    /**
     * 上一次会话记住的仪表 IP。沿用旧组时如果组里已经有客户端，说明仪表早就进组了，
     * 它不会再回 0x53，这时可以直接拿这个 IP 建链路，不用等一个永远不会来的应答。
     */
    private val rememberedRemoteIp: String? = null,
    /**
     * 投屏中蓝牙通道彻底恢复不了时回调（null = 直接判断开）。
     * 上层会在这里探一下 10930：还通就保留投屏，不通才真正停。
     */
    private val onBluetoothLost: ((String) -> Unit)? = null,
) {
    data class Device(val address: String, val name: String)
    data class ScanState(val devices: List<Device> = emptyList(), val status: String = "", val scanning: Boolean = false)

    class Scanner(private val context: Context) {
        private val main = Handler(Looper.getMainLooper())
        private val mutableState = MutableStateFlow(ScanState())
        val state = mutableState.asStateFlow()
        private var scanner: BluetoothLeScanner? = null
        private var callback: ScanCallback? = null
        private var showAll = false
        private val timeout = Runnable { stop() }

        fun start(includeAllNamed: Boolean = false) {
            stop()
            showAll = includeAllNamed
            mutableState.value = ScanState()
            if (!hasPermissions(context, scan = true)) {
                stop("请允许蓝牙与附近设备权限")
                return
            }
            try {
                val bleScanner = adapter(context)?.bluetoothLeScanner
                if (bleScanner == null) {
                    stop("请开启蓝牙后重新扫描仪表")
                    return
                }
                val candidate = object : ScanCallback() {
                    override fun onScanResult(callbackType: Int, result: ScanResult) {
                        val bleDevice = result.device ?: return
                        val name = (result.scanRecord?.deviceName ?: runCatching { bleDevice.name }.getOrNull()).orEmpty().trim()
                        val hasEasyConnUuid = result.scanRecord?.serviceUuids?.contains(ParcelUuid(EasyConnBleProtocol.ADVERTISED_SERVICE_UUID)) == true
                        val matchesName = name.startsWith("KY", ignoreCase = true) ||
                            name.startsWith("EC_", ignoreCase = true) ||
                            name.startsWith("EC-", ignoreCase = true) ||
                            name.contains("CARBIT", ignoreCase = true) ||
                            name.contains("EASYCONN", ignoreCase = true)
                        if (!hasEasyConnUuid && !matchesName && !(showAll && name.isNotEmpty())) return
                        val found = Device(bleDevice.address, name.ifEmpty { "EasyConn (${bleDevice.address.takeLast(5)})" })
                        main.post {
                            if (callback !== this) return@post
                            val current = mutableState.value
                            if (current.devices.none { it.address == found.address }) {
                                mutableState.value = current.copy(devices = current.devices + found)
                            }
                        }
                    }

                    override fun onScanFailed(errorCode: Int) {
                        main.post { if (callback === this) stop("仪表蓝牙扫描失败（$errorCode）") }
                    }
                }
                scanner = bleScanner
                callback = candidate
                mutableState.value = ScanState(status = "正在扫描亿连仪表蓝牙…", scanning = true)
                bleScanner.startScan(
                    null,
                    ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(),
                    candidate,
                )
                main.postDelayed(timeout, 15_000)
            } catch (_: SecurityException) {
                stop("请允许蓝牙扫描权限")
            } catch (_: IllegalStateException) {
                stop("请开启蓝牙后重新扫描仪表")
            }
        }

        fun stop(status: String? = null) {
            main.removeCallbacks(timeout)
            callback?.let { cb -> runCatching { scanner?.stopScan(cb) } }
            callback = null
            scanner = null
            val current = mutableState.value
            if (status != null || current.scanning) {
                mutableState.value = current.copy(
                    scanning = false,
                    status = status ?: if (current.devices.isEmpty())
                        "未找到亿连仪表蓝牙，请打开仪表「连接设置 → WIFI连接」页面后重试"
                    else "点击下方仪表蓝牙开始配网连接",
                )
            }
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private val assembler = EasyConnBleProtocol.FrameAssembler()
    private val writeQueue = ArrayDeque<ByteArray>()
    private var gatt: BluetoothGatt? = null
    private var characteristic: BluetoothGattCharacteristic? = null
    private var writeInFlight = false
    private var closed = false
    private var routeDelivered = false
    private var deliveredRemoteIp: String? = null
    private var buildNetRetries = 0
    private var buildNetRetryPending = false
    private var p2pStarted = false
    private var apInfoSent = false
    // 传 context：租约要落盘，重启后才能认出「上一次自己留下的组」，不再靠 DIRECT-EC- 前缀猜。
    private val groupLease = GroupLease(context)
    private var busyRetries = 0
    private var handshakeAccepted = false
    private var groupCleanupRetries = 0
    private var joinTeardownAttempts = 0
    private var connectAttempts = 0
    private var reconnectAttempts = 0
    private var silentRecovery = false
    private var p2pManager: WifiP2pManager? = null
    private var p2pChannel: WifiP2pManager.Channel? = null
    private var receiverRegistered = false
    private var p2pInterface: String? = null
    private var localIp: Inet4Address? = null
    private var apInfoResends = 0
    private var apRebuilds = 0
    private var lastApSsid: String? = null
    private var lastApPwd: String? = null

    /**
     * 投屏期间蓝牙上没有业务，链路会被 supervision timeout 判掉（日志里正是 36 秒后 status=8）。
     * 每 2 秒读一次 RSSI 保活：9 秒、4 秒实测都挡不住（4 秒时 12-30 14:51 仍 status=8 掉链）。
     */
    private val bleKeepAlive: Runnable = object : Runnable {
        override fun run() {
            if (closed) return
            val g = gatt
            if (g != null) runCatching { g.readRemoteRssi() }
            main.postDelayed(this, BLE_KEEP_ALIVE_MS)
        }
    }

    /**
     * 下发 0x52 后迟迟收不到 0x53（仪表没说自己的 IP）：重发一次；仍无响应就拆组重建一次；
     * 重建后还不回才判失败。
     *
     * 为什么不再直接判失败：0x53 是「建网请求 0x50」的应答，仪表只在刚被要求建网、还没入组时回。
     * 沿用旧组时它多数根本不回（今天 15:35、15:37、16:16、16:17、16:23 五次全部白等 12 秒判死），
     * 而新建组的几次 0x53 都在 1.5 秒内就回来（16:12 DIRECT-EC-3347、16:24 DIRECT-EC-3518、
     * 16:48 DIRECT-EC-4655 全部一次成功）。所以旧组等不到 0x53 就该当“这组废了”处理，重建。
     */
    private val apInfoWatchdog: Runnable = Runnable {
        if (closed || routeDelivered) return@Runnable
        val ssid = lastApSsid ?: return@Runnable
        val pwd = lastApPwd ?: return@Runnable
        if (apInfoResends >= 2) {
            if (apRebuilds < 1) {
                apRebuilds++
                onLog("亿连 P2P：两次重发仍无仪表 0x53，判定当前组不可用，改为拆除重建（第 $apRebuilds 次）")
                // 停掉旧组的轮询并允许重新下发，等新组就绪后 onGroupUpdated 会重新发 0x52
                apInfoSent = false
                apInfoResends = 0
                groupCleanupRetries = 0
                main.removeCallbacks(groupPollTask)
                main.removeCallbacks(apInfoWatchdog)
                removeGroupThenRebuild()
                return@Runnable
            }
            fail("仪表没有回应网络信息（0x53），请确认仪表停留在「WIFI连接」二维码界面后重试")
            return@Runnable
        }
        apInfoResends++
        onLog("亿连 P2P：4 秒内没收到仪表 0x53，重发 AP 信息（第 $apInfoResends 次）")
        enqueueFrame(EasyConnBleProtocol.apInfoFrame(ssid, pwd))
        main.postDelayed(apInfoWatchdog, 4_000L)
    }

    private val attemptTimeout = Runnable {
        // 单次连接窗口：配网阶段超时就换一次重试，投屏阶段超时就静默恢复通道。
        if (closed) return@Runnable
        val reason = if (silentRecovery) "恢复连接超时 ${RECOVERY_TIMEOUT_MS / 1000}s"
        else "连接超时 ${CONNECT_TIMEOUT_MS / 1000}s"
        if (routeDelivered) scheduleSilentRecovery(reason) else retryProvisioning(reason)
    }
    private val writeTimeout = Runnable {
        recoverOrFail("亿连仪表蓝牙写入超时")
    }
    private val buildNetRetry = Runnable {
        buildNetRetryPending = false
        if (!closed && !p2pStarted) {
            buildNetRetries++
            enqueueFrame(EasyConnBleProtocol.buildNetRequestFrame())
        }
    }
    private val groupPollTask = object : Runnable {
        override fun run() {
            if (closed || apInfoSent) return
            queryGroupInfo()
            main.postDelayed(this, 400)
        }
    }

    private val p2pReceiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context, intent: Intent) {
            if (closed) return
            if (WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION == intent.action) {
                @Suppress("DEPRECATION")
                val networkInfo = intent.getParcelableExtra<NetworkInfo>(WifiP2pManager.EXTRA_NETWORK_INFO)
                if (networkInfo != null && !networkInfo.isConnected) {
                    if (routeDelivered) {
                        fail("P2P 热点已断开")
                    }
                } else {
                    queryGroupInfo()
                }
            }
        }
    }

    fun start() {
        main.post {
            if (closed) return@post
            if (!hasPermissions(context, scan = false)) {
                fail("请先授予蓝牙及附近 Wi-Fi 设备权限")
                return@post
            }
            val bluetooth = adapter(context)
            if (bluetooth?.isEnabled != true) {
                fail("请开启蓝牙后重试")
                return@post
            }
            connectAttempts = 1
            apRebuilds = 0
            openGatt(recovery = false)
        }
    }

    /**
     * 连一次 BLE。status=147(0x93 GATT_ERROR)/8 这类失败多半是仪表刚被上一次连接占着，
     * 直接判死就会像日志里那样「自动重连」几秒就结束，所以这里改成失败换一次重试。
     */
    private fun openGatt(recovery: Boolean) {
        if (closed) return
        silentRecovery = recovery
        main.removeCallbacks(attemptTimeout)
        closeGattQuietly()
        val bluetooth = adapter(context)
        if (bluetooth?.isEnabled != true) {
            if (recovery) {
                onLog("亿连 BLE：蓝牙已关闭，停止恢复通道")
                return
            }
            fail("请开启蓝牙后重试")
            return
        }
        if (recovery) {
            onStatus("正在恢复仪表蓝牙通道…", false)
            onLog("亿连 BLE：尝试恢复通道（第 $reconnectAttempts 次）")
        } else {
            onStatus("正在连接仪表蓝牙 ${device.name}…", true)
            onLog("亿连 BLE：开始连接 ${device.name} (${device.address})（第 $connectAttempts 次）")
        }
        // 恢复态不需要 12 秒：仪表就在旁边，5 秒没连上基本就是人走了/仪表断电，早点判，早点停投屏
        // 首连也用 6 秒：12 秒太久了（日志 22:05:30 白等 24 秒才在第三次连上）。
        main.postDelayed(attemptTimeout, if (recovery) RECOVERY_TIMEOUT_MS else CONNECT_TIMEOUT_MS)
        try {
            val connection: BluetoothGatt? = bluetooth.getRemoteDevice(device.address)
                .connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
            if (connection == null) {
                if (recovery) scheduleSilentRecovery("无法发起连接") else fail("无法发起仪表蓝牙连接")
                return
            }
            gatt = connection
        } catch (e: RuntimeException) {
            if (recovery) scheduleSilentRecovery("连接异常：${e.message}") else fail("仪表蓝牙连接异常：${e.message}")
        }
    }

    private fun closeGattQuietly() {
        val active = gatt
        gatt = null
        characteristic = null
        writeInFlight = false
        writeQueue.clear()
        assembler.reset()
        main.removeCallbacks(writeTimeout)
        if (active != null) {
            runCatching { active.disconnect() }
            runCatching { active.close() }
        }
    }

    /** 配网阶段（还没拿到仪表 IP）失败：最多试 3 次，间隔 1.2s/2.4s。 */
    private fun retryProvisioning(reason: String) {
        if (closed) return
        main.removeCallbacks(attemptTimeout)
        closeGattQuietly()
        if (connectAttempts >= MAX_CONNECT_ATTEMPTS) {
            fail("$reason（已重试 $MAX_CONNECT_ATTEMPTS 次）")
            return
        }
        connectAttempts++
        val delay = 1_200L * (connectAttempts - 1)
        onLog("亿连 BLE：第 ${connectAttempts - 1} 次连接未成功（$reason），${delay}ms 后第 $connectAttempts 次重试")
        main.postDelayed({ if (!closed && !routeDelivered) openGatt(recovery = false) }, delay)
    }

    /**
     * 投屏阶段蓝牙掉线：先短暂静默恢复（3 秒、6 秒各一次）；仍然连不上就交给上层判断——
     * 上层会探一下仪表 10930：仪表 Wi-Fi 还活着（只是蓝牙超时）就保留投屏继续重连蓝牙，
     * 真的走了/断电才停止投屏。没有上层回调时退回直接判断开。
     */
    private fun scheduleSilentRecovery(reason: String) {
        if (closed) return
        main.removeCallbacks(attemptTimeout)
        closeGattQuietly()
        if (reconnectAttempts >= LINK_LOST_ATTEMPTS) {
            onLog("亿连 BLE：蓝牙通道连续 $LINK_LOST_ATTEMPTS 次未能恢复（$reason）")
            val handler = onBluetoothLost
            if (handler != null) {
                handler(reason)
                return
            }
            fail("仪表蓝牙已断开（$reason），投屏已停止")
            return
        }
        reconnectAttempts++
        // 第一次别等：status=8 之后 1 秒内直连基本都能连上（日志 22:06 起每次都要白等 3 秒）。
        val delay = if (reconnectAttempts == 1) 1_000L else 3_000L * (reconnectAttempts - 1)
        onLog("亿连 BLE：${delay}ms 后第 $reconnectAttempts 次尝试恢复蓝牙通道（$reason）")
        main.postDelayed({ if (!closed) openGatt(recovery = true) }, delay)
    }

    /** 上层确认仪表 10930 仍应答后调用：接着用 15 秒一拍的慢节奏继续重建蓝牙通道。 */
    internal fun keepTryingBluetooth() {
        if (closed || !routeDelivered) return
        reconnectAttempts = 0
        main.removeCallbacks(attemptTimeout)
        onLog("亿连 BLE：按上层要求继续重连蓝牙通道（15 秒后下一次）")
        main.postDelayed({ if (!closed && routeDelivered) openGatt(recovery = true) }, 15_000L)
    }

    /** 上层判定确实断开了：走正常失败收尾（关 GATT、通知 onFailed）。 */
    internal fun forceFail(reason: String) {
        if (closed) return
        fail(reason)
    }

    private val gattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) = onMain(g) {
            if (status != BluetoothGatt.GATT_SUCCESS || newState == BluetoothProfile.STATE_DISCONNECTED) {
                if (!routeDelivered) {
                    retryProvisioning("仪表蓝牙已断开（status=$status）")
                } else {
                    onLog("亿连 BLE：蓝牙通道已断开（status=$status），保持当前 Wi-Fi 投屏并尝试恢复通道")
                    scheduleSilentRecovery("status=$status")
                }
                return@onMain
            }
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                if (silentRecovery) {
                    onLog("亿连 BLE：恢复连接已建立，正在发现服务")
                    if (!g.discoverServices()) scheduleSilentRecovery("无法发现服务")
                    return@onMain
                }
                onStatus("蓝牙已连接，正在发现服务…", true)
                onLog("亿连 BLE：GATT 已连接，发现服务（${g.device.address}）")
                if (!g.discoverServices()) fail("无法发现仪表蓝牙服务")
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) = onMain(g) {
            if (status != BluetoothGatt.GATT_SUCCESS) {
                recoverOrFail("发现仪表蓝牙服务失败（$status）")
                return@onMain
            }
            onLog("亿连 BLE：发现服务 ${g.services.size} 个：${g.services.joinToString(",") { it.uuid.toString().substring(4, 8) }}")
            val targetChar = g.services.firstNotNullOfOrNull { svc ->
                svc.getCharacteristic(EasyConnBleProtocol.CHARACTERISTIC_UUID)
            }
            if (targetChar == null) {
                recoverOrFail("未找到亿连配网特征值 (0000b362)")
                return@onMain
            }
            val cccd = targetChar.getDescriptor(EasyConnBleProtocol.CCCD_UUID)
            if (cccd == null) {
                recoverOrFail("亿连配网特征值缺少通知描述符")
                return@onMain
            }
            val notifyValue = when {
                (targetChar.properties and BluetoothGattCharacteristic.PROPERTY_NOTIFY) != 0 ->
                    BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                (targetChar.properties and BluetoothGattCharacteristic.PROPERTY_INDICATE) != 0 ->
                    BluetoothGattDescriptor.ENABLE_INDICATION_VALUE
                else -> {
                    recoverOrFail("亿连配网特征值不支持通知")
                    return@onMain
                }
            }
            characteristic = targetChar
            if (!g.setCharacteristicNotification(targetChar, true) || !writeDescriptorCompat(g, cccd, notifyValue)) {
                recoverOrFail("无法启用仪表蓝牙通知")
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) = onMain(g) {
            if (descriptor.uuid != EasyConnBleProtocol.CCCD_UUID) return@onMain
            if (status != BluetoothGatt.GATT_SUCCESS) {
                recoverOrFail("启用仪表蓝牙通知失败（$status）")
                return@onMain
            }
            main.removeCallbacks(attemptTimeout)
            if (silentRecovery) {
                // 投屏中恢复通道：只重建 GATT 通道，不再回 0x30/0x50，避免打断已建立的 P2P 组。
                reconnectAttempts = 0
                onStatus("蓝牙通道已恢复", false)
                onLog("亿连 BLE：蓝牙通道已恢复（不回握手，保持现有投屏会话）")
                return@onMain
            }
            onStatus("正在与仪表蓝牙握手…", true)
            onLog("亿连 BLE：通知已启用，发送握手 (0x30)")
            main.postDelayed({
                if (!closed && gatt === g) {
                    enqueueFrame(EasyConnBleProtocol.handshakeFrame(phoneId))
                }
            }, 150)
        }

        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray) {
            if (ch.uuid == EasyConnBleProtocol.CHARACTERISTIC_UUID) {
                val copy = value.copyOf()
                onMain(g) { handleIncoming(copy) }
            }
        }

        @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic) {
            if (Build.VERSION.SDK_INT < 33 && ch.uuid == EasyConnBleProtocol.CHARACTERISTIC_UUID) {
                val copy = ch.value?.copyOf() ?: return
                onMain(g) { handleIncoming(copy) }
            }
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) = onMain(g) {
            if (ch.uuid != EasyConnBleProtocol.CHARACTERISTIC_UUID) return@onMain
            main.removeCallbacks(writeTimeout)
            writeInFlight = false
            if (status != BluetoothGatt.GATT_SUCCESS) {
                recoverOrFail("仪表蓝牙写入失败（$status）")
                return@onMain
            }
            main.postDelayed({ if (!closed) pumpWrites() }, 15)
        }
    }

    private fun handleIncoming(chunk: ByteArray) {
        for (frame in assembler.append(chunk)) {
            when (frame.cmd) {
                EasyConnBleProtocol.CMD_HANDSHAKE_RESP, EasyConnBleProtocol.CMD_HANDSHAKE_REQ -> {
                    if (handshakeAccepted || p2pStarted || !model.acceptsBleHandshake(frame.cmd)) continue
                    handshakeAccepted = true
                    onLog("亿连 BLE：收到握手响应 (0x${frame.cmd.toString(16)}, ${frame.payload.size} 字节)，请求建网 (0x50)")
                    onStatus("蓝牙握手成功，正在请求建网…", true)
                    main.removeCallbacks(buildNetRetry)
                    buildNetRetryPending = false
                    buildNetRetries = 0
                    enqueueFrame(EasyConnBleProtocol.buildNetRequestFrame())
                }
                EasyConnBleProtocol.CMD_BUILD_NET -> {
                    val status = EasyConnBleProtocol.parseBuildNetStatus(frame.payload)
                    onLog("亿连 BLE：建网响应 (0x50) status=$status")
                    if (status == EasyConnBleProtocol.BUILD_STATUS_NOT_READY) {
                        if (p2pStarted || buildNetRetryPending) continue
                        if (buildNetRetries < 30) {
                            buildNetRetryPending = main.postDelayed(buildNetRetry, 350)
                        } else {
                            fail("仪表未就绪建网（status=-1），请重新进入仪表 WIFI 连接页")
                        }
                    } else if (status == EasyConnBleProtocol.BUILD_STATUS_PHONE_P2P_GO || status == 0) {
                        if (!p2pStarted) {
                            p2pStarted = true
                            main.removeCallbacks(buildNetRetry)
                            buildNetRetryPending = false
                            startP2pGroup()
                        }
                    } else {
                        fail("仪表返回未知建网状态（status=$status）")
                    }
                }
                EasyConnBleProtocol.CMD_CAR_NET_INFO -> {
                    val ip = EasyConnBleProtocol.parseCarIpv4(frame.payload)
                    onLog("亿连 BLE：收到仪表网络信息 (0x53) ip=$ip")
                    if (ip == null) {
                        onLog("亿连 BLE：未能解析仪表 IPv4：${frame.payloadText()}")
                        return
                    }
                    deliverRoute(ip)
                }
                else -> {
                    onLog("亿连 BLE：收到帧 cmd=0x${frame.cmd.toString(16)} len=${frame.payload.size}")
                }
            }
        }
    }

    private fun startP2pGroup() {
        onStatus("正在手机端创建 Wi-Fi Direct 热点…", true)
        val manager = context.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
        if (manager == null) {
            fail("此设备不支持 Wi-Fi Direct")
            return
        }
        p2pManager = manager
        val channel = manager.initialize(context, Looper.getMainLooper()) {
            if (!closed) fail("P2P 系统通道已关闭")
        }
        if (channel == null) {
            fail("无法初始化 Wi-Fi Direct 通道")
            return
        }
        p2pChannel = channel
        val filter = IntentFilter(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION)
        if (Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(p2pReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            context.registerReceiver(p2pReceiver, filter)
        }
        receiverRegistered = true

        checkThenCreate()
    }

    private fun checkThenCreate() {
        if (closed) return
        val manager = p2pManager ?: return
        val channel = p2pChannel ?: return
        manager.requestGroupInfo(channel) { existing ->
            if (closed) return@requestGroupInfo
            if (existing == null) {
                createGroupInternal()
                return@requestGroupInfo
            }
            // 只认「本应用自己建的组」：内存租约 + 重启后落盘的历史租约。
            // 不能因为组名像 DIRECT-EC- 就认领 —— 手机作为客户端时也可能看到空的 clientList，
            // 据此拆除会打断原厂应用或其他车辆的连接（PR #436 review 第 1 点）。
            val ours = existing.isGroupOwner &&
                groupLease.owns(existing.networkName, existing.passphrase, existing.`interface`)
            if (!ours) {
                val foreignSsid = existing.networkName.orEmpty()
                val foreignClients = existing.clientList?.size ?: 0
                val known = groupLease.knownNames().joinToString(",").ifEmpty { "无" }
                // 未知组只提示：不接管、不拆除。自己上一次留下的组靠上面的持久化租约认领，不再靠猜。
                onLog("亿连 P2P：发现不属于本应用的组 $foreignSsid（客户端 $foreignClients 个，GO=${existing.isGroupOwner}，口令${if (existing.passphrase.isNullOrEmpty()) "读不回" else "有"}，本应用记得的组：$known），只提示，不接管也不拆除")
                fail("已有其他 Wi-Fi Direct 连接（$foreignSsid，客户端 $foreignClients 个），请先断开后重试")
                return@requestGroupInfo
            }
            val ssid = existing.networkName.orEmpty()
            val pwd = existing.passphrase.orEmpty()
            val iface = existing.`interface`.orEmpty()
            if (forceRebuild) {
                // 上一轮是 No route to host（仪表已离开该组）死的：这个组留着只会再骗一次 0x53，直接拆掉重建。
                onLog("亿连 P2P：上次会话路由已丢失（No route to host），不沿用旧组 $ssid，直接拆除重建")
                groupCleanupRetries = 0
                removeGroupThenRebuild()
                return@requestGroupInfo
            }
            if (pwd.isEmpty()) {
                // 组确实是本应用的（组名是我们落盘的随机串），但口令读不回来，没法下发给仪表。
                // 仪表若已在组内（客户端 >0）且记住的 IP 同网段，就不用口令，直接用 IP 建链。
                val joinedNow = (existing.clientList?.size ?: 0) > 0
                val rememberedNow = rememberedRemoteIp
                if (joinedNow && rememberedNow != null && sameSubnet24(findLocalIpv4(iface), rememberedNow)) {
                    onLog("亿连 P2P：本应用旧组 $ssid 口令读不回来，但仪表已在组内且 IP $rememberedNow 同网段，直接建链")
                    main.removeCallbacks(apInfoWatchdog)
                    main.postDelayed({
                        if (!closed && !routeDelivered) deliverRoute(rememberedNow)
                    }, 400L)
                    return@requestGroupInfo
                }
                // 否则只拆「自己的组」重建；别人的组在上面 !ours 分支已经放过，不会被碰。
                onLog("亿连 P2P：本应用旧组 $ssid 的口令读不回来（ROM 隐藏），拆除自建组重建")
                groupCleanupRetries = 0
                removeGroupThenRebuild()
                return@requestGroupInfo
            }
            val adoptable = ssid.isNotEmpty() && pwd.isNotEmpty() && findLocalIpv4(iface) != null
            if (adoptable) {
                // 组还在、还是本机当组主：直接沿用，把现有 ssid/密码下发给仪表，比拆了重建更快更稳。
                onLog("亿连 P2P：沿用上次会话的组 $ssid（iface=$iface，客户端 ${existing.clientList?.size ?: 0} 个），不拆除，直接下发 (0x52)")
                groupLease.created(ssid, pwd)
                onGroupUpdated(existing)
                // 组里已经有客户端，但「有客户端」≠「就是上次那台仪表」：记住的 IP 必须落在这个组的网段里才算。
                // 18:00 那几轮白等 12 秒、然后去拆组被 BUSY 挡死；这里只用能证实的同一台仪表，否则照常下发 AP 信息等 0x53。
                val joined = (existing.clientList?.size ?: 0) > 0
                val remembered = rememberedRemoteIp
                if (joined && remembered != null && sameSubnet24(findLocalIpv4(iface), remembered)) {
                    onLog("亿连 P2P：旧组里已有仪表且记住的 IP $remembered 与本机组同网段，跳过 0x53 直接建链路")
                    main.removeCallbacks(apInfoWatchdog)
                    main.postDelayed({
                        if (!closed && !routeDelivered) deliverRoute(remembered)
                    }, 400L)
                    return@requestGroupInfo
                }
                if (joined && remembered != null) {
                    onLog("亿连 P2P：旧组里有客户端，但记住的 IP $remembered 不在本机组网段或已过期，不跳 0x53，按正常配网确认目标")
                }
                main.postDelayed({
                    if (!closed && !apInfoSent) {
                        onLog("亿连 P2P：沿用组 $ssid 未能下发 AP 信息，改为拆除重建")
                        groupCleanupRetries = 0
                        removeGroupThenRebuild()
                    }
                }, 5000)
                return@requestGroupInfo
            }
            onLog("亿连 P2P：核对上次未释放的本车组，继续配网")
            groupLease.created(ssid, pwd)
            onGroupUpdated(existing)
        }
    }

    private fun removeGroupThenRebuild() {
        val manager = p2pManager ?: return
        val channel = p2pChannel ?: return
        if (groupCleanupRetries >= 3) {
            fail("残留的 Wi-Fi Direct 组无法拆除，请关闭再打开手机 Wi-Fi 后重试")
            return
        }
        groupCleanupRetries++
        // 先取消可能还在排队的连接/发现请求，否则 removeGroup 会被系统判为 BUSY 而一直拆不掉。
        runCatching { manager.cancelConnect(channel, null) }
        runCatching { manager.stopPeerDiscovery(channel, null) }
        onLog("亿连 P2P：拆除残留组（第 $groupCleanupRetries 次）")
        runCatching {
            manager.removeGroup(channel, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    if (!closed) awaitGroupGone(0)
                }

                override fun onFailure(reason: Int) {
                    onLog("亿连 P2P：拆除残留组失败 reason=$reason")
                    if (!closed) awaitGroupGone(0)
                }
            })
        }.onFailure { if (!closed) awaitGroupGone(0) }
    }

    /** removeGroup 的回调成功不代表组真的没了，必须轮询到 requestGroupInfo 返回 null。 */
    private fun awaitGroupGone(poll: Int) {
        val manager = p2pManager ?: return
        val channel = p2pChannel ?: return
        if (closed) return
        manager.requestGroupInfo(channel) { group ->
            if (closed) return@requestGroupInfo
            if (group == null) {
                onLog("亿连 P2P：残留组已消失，重新建组")
                main.postDelayed({ if (!closed) checkThenCreate() }, 400)
                return@requestGroupInfo
            }
            if (poll < 12) {
                main.postDelayed({ if (!closed) awaitGroupGone(poll + 1) }, 600)
                return@requestGroupInfo
            }
            onLog("亿连 P2P：残留组 ${group.networkName} 仍在（客户端 ${group.clientList?.size ?: 0} 个），再拆一次")
            if (!closed) removeGroupThenRebuild()
        }
    }

    private fun retryBusy(reason: Int): Boolean {
        if (reason != WifiP2pManager.BUSY || busyRetries++ >= 2) return false
        onLog("亿连 P2P：系统忙（BUSY），1.5 秒后重新检查（第 $busyRetries 次）")
        main.postDelayed(::checkThenCreate, 1_500)
        return true
    }

    private fun createGroupInternal() {
        val manager = p2pManager ?: return
        val channel = p2pChannel ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val ssid = "DIRECT-EC-${randomDigits(4)}"
            val pwd = randomPassphrase(12)
            val config = runCatching {
                WifiP2pConfig.Builder()
                    .setNetworkName(ssid)
                    .setPassphrase(pwd)
                    .setGroupOperatingBand(WifiP2pConfig.GROUP_OWNER_BAND_5GHZ)
                    .build()
            }.getOrNull()
            if (config != null) {
                onLog("亿连 P2P：创建 5GHz 组主 $ssid")
                manager.createGroup(channel, config, object : WifiP2pManager.ActionListener {
                    override fun onSuccess() {
                        if (!closed) {
                            groupLease.created(ssid, pwd)
                            onLog("亿连 P2P：5GHz 组主创建请求成功，等待接口就绪")
                            main.post(groupPollTask)
                        }
                    }

                    override fun onFailure(reason: Int) {
                        if (!closed) {
                            if (retryBusy(reason)) return
                            onLog("亿连 P2P：5GHz 组主失败（$reason），回退到默认创建")
                            createDefaultGroup()
                        }
                    }
                })
                return
            }
        }
        createDefaultGroup()
    }

    private fun createDefaultGroup() {
        val manager = p2pManager ?: return
        val channel = p2pChannel ?: return
        manager.createGroup(channel, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                if (!closed) {
                    groupLease.created()
                    onLog("亿连 P2P：默认组主创建请求成功，等待接口就绪")
                    main.post(groupPollTask)
                }
            }

            override fun onFailure(reason: Int) {
                if (!closed && !retryBusy(reason)) fail("创建 Wi-Fi Direct 热点失败（$reason），请关闭手机个人热点并打开 Wi-Fi 后重试")
            }
        })
    }

    private fun queryGroupInfo() {
        val manager = p2pManager ?: return
        val channel = p2pChannel ?: return
        if (closed) return
        manager.requestGroupInfo(channel) { group ->
            if (closed || group == null) return@requestGroupInfo
            onGroupUpdated(group)
        }
    }

    private fun onGroupUpdated(group: WifiP2pGroup) {
        if (!group.isGroupOwner) return
        val ssid = group.networkName.orEmpty()
        val pwd = group.passphrase.orEmpty()
        val iface = group.`interface`.orEmpty()
        if (ssid.isEmpty() || pwd.isEmpty() || iface.isEmpty()) return

        if (!groupLease.confirm(ssid, pwd, iface)) return
        val local = findLocalIpv4(iface) ?: return
        p2pInterface = iface
        localIp = local

        if (!apInfoSent) {
            apInfoSent = true
            apInfoResends = 0
            lastApSsid = ssid
            lastApPwd = pwd
            main.removeCallbacks(groupPollTask)
            main.removeCallbacks(apInfoWatchdog)
            main.postDelayed(apInfoWatchdog, 4_000L)
            onLog("亿连 P2P：热点就绪 ssid=$ssid iface=$iface ip=${local.hostAddress}，通过蓝牙下发 (0x52)")
            onStatus("已建热点 $ssid，等待仪表连入…", true)
            enqueueFrame(EasyConnBleProtocol.apInfoFrame(ssid, pwd))
        }
    }

    private fun deliverRoute(remoteIpStr: String) {
        if (routeDelivered && deliveredRemoteIp == remoteIpStr) return
        val iface = p2pInterface
        val local = localIp ?: iface?.let(::findLocalIpv4)
        if (iface == null || local == null) {
            onLog("亿连 P2P：收到仪表 IP $remoteIpStr，但本地 P2P 接口尚未就绪，稍后重试")
            main.postDelayed({ if (!closed && !routeDelivered) deliverRoute(remoteIpStr) }, 300)
            return
        }
        val remote = parseNumericIpv4(remoteIpStr)
        if (remote == null) {
            fail("仪表返回的 IPv4 无效：$remoteIpStr")
            return
        }
        confirmInstrumentJoined(remoteIpStr, 0) { publishRoute(iface, local, remote) }
    }

    /**
     * 仪表报了自己的 IP，不代表它真的进了这个组：沿用的旧组里可能只有手机、客户端 0 个，
     * 那样后面 TCP 10930 必然连不上（日志 18:40 "客户端 0 个" → Read timed out 即此因）。
     * 这里在宣布“链路就绪”之前确认组里已有仪表客户端；没有则拆组重建。
     */
    private fun confirmInstrumentJoined(remoteIpStr: String, round: Int, publish: () -> Unit) {
        if (closed) return
        val manager = p2pManager
        val channel = p2pChannel
        if (manager == null || channel == null) {
            publish()
            return
        }
        manager.requestGroupInfo(channel) { group ->
            if (closed) return@requestGroupInfo
            val clients = group?.clientList?.size ?: 0
            if (clients > 0) {
                onLog("亿连 P2P：确认仪表已进组（$clients 个客户端）")
                publish()
                return@requestGroupInfo
            }
            if (round < 3) {
                main.postDelayed({ if (!closed) confirmInstrumentJoined(remoteIpStr, round + 1, publish) }, 400)
                return@requestGroupInfo
            }
            if (joinTeardownAttempts < 1) {
                joinTeardownAttempts++
                onLog("亿连 P2P：组里没有仪表（客户端 0 个），改拆除重建（第 $joinTeardownAttempts 次）")
                deliveredRemoteIp = null
                groupCleanupRetries = 0
                removeGroupThenRebuild()
                return@requestGroupInfo
            }
            onLog("亿连 P2P：组里仍看不到仪表客户端，先按现有组继续尝试")
            publish()
        }
    }

    private fun publishRoute(iface: String, local: Inet4Address, remote: Inet4Address) {
        if (closed) return
        // Android 16 marks P2P Group Owner interfaces (p2p0) as LOCAL_NETWORK where
        // Network.bindSocket() fails with EPERM for unprivileged apps; kernel rule 20000
        // routes 192.168.49.0/24 directly via p2p0 when bound to localIp (192.168.49.1).
        val target = Target(device.name, device.address)
        val route = P2pController.Route(target, iface, local, remote, null)
        routeDelivered = true
        deliveredRemoteIp = remote.hostAddress
        main.removeCallbacks(attemptTimeout)
        main.removeCallbacks(apInfoWatchdog)
        silentRecovery = false
        reconnectAttempts = 0
        joinTeardownAttempts = 0
        main.removeCallbacks(bleKeepAlive)
        main.postDelayed(bleKeepAlive, BLE_KEEP_ALIVE_MS)
        onLog("亿连链路就绪：$iface ${local.hostAddress} → ${remote.hostAddress}")
        onRoute(route)
    }

    private fun findLocalIpv4(iface: String): Inet4Address? = runCatching {
        val ni = NetworkInterface.getByName(iface) ?: return@runCatching null
        Collections.list(ni.inetAddresses)
            .filterIsInstance<Inet4Address>()
            .firstOrNull { !it.isLoopbackAddress }
    }.getOrNull()

    /**
     * 记住的仪表 IP 必须落在本机组网段（/24）里，才能当「同一台仪表」用。
     * 换车后旧缓存 IP 属于另一台仪表，靠这一条就过不去（PR #436 review 第 2 点）。
     */
    private fun sameSubnet24(local: Inet4Address?, remote: String): Boolean {
        val remoteV4 = runCatching { InetAddress.getByName(remote) as? Inet4Address }.getOrNull() ?: return false
        val mine = local?.address ?: return false
        val other = remoteV4.address
        if (mine.size < 4 || other.size < 4) return false
        if (mine[0] != other[0] || mine[1] != other[1] || mine[2] != other[2]) return false
        return remoteV4 != local
    }

    private fun findP2pNetwork(iface: String): Network? {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return null
        @Suppress("DEPRECATION")
        for (net in cm.allNetworks) {
            val lp = cm.getLinkProperties(net)
            if (lp != null && iface == lp.interfaceName) return net
        }
        return null
    }

    private fun enqueueFrame(frame: ByteArray) {
        if (closed) return
        for (chunk in EasyConnBleProtocol.chunks(frame, 20)) {
            writeQueue.addLast(chunk)
        }
        pumpWrites()
    }

    @Suppress("DEPRECATION")
    private fun pumpWrites() {
        if (closed || writeInFlight) return
        val g = gatt ?: return
        val ch = characteristic ?: return
        val chunk = writeQueue.pollFirst() ?: return
        val writeType = if ((ch.properties and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE) != 0) {
            BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
        } else {
            BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        }
        writeInFlight = true
        val ok = try {
            if (Build.VERSION.SDK_INT >= 33) {
                g.writeCharacteristic(ch, chunk, writeType) == BluetoothStatusCodes.SUCCESS
            } else {
                ch.writeType = writeType
                ch.value = chunk
                g.writeCharacteristic(ch)
            }
        } catch (_: SecurityException) {
            false
        }
        if (!ok) {
            writeInFlight = false
            recoverOrFail("无法写入仪表蓝牙数据")
            return
        }
        main.postDelayed(writeTimeout, 5_000)
    }

    @Suppress("DEPRECATION")
    private fun writeDescriptorCompat(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, value: ByteArray): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= 33) {
                g.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
            } else {
                descriptor.value = value
                g.writeDescriptor(descriptor)
            }
        } catch (_: SecurityException) {
            false
        }
    }

    private fun onMain(g: BluetoothGatt, action: () -> Unit) {
        main.post {
            if (closed || g !== gatt) return@post
            try {
                action()
            } catch (_: SecurityException) {
                fail("仪表蓝牙权限已撤销")
            }
        }
    }

    private fun fail(reason: String) {
        if (closed) return
        onLog("亿连 BLE 结束：$reason")
        cleanup()
        onFailed(reason)
    }

    private fun recoverOrFail(reason: String) {
        if (silentRecovery) scheduleSilentRecovery(reason) else fail(reason)
    }

    fun close() {
        if (Looper.myLooper() == Looper.getMainLooper()) cleanup()
        else main.post(::cleanup)
    }

    private fun cleanup() {
        if (closed) return
        closed = true
        main.removeCallbacksAndMessages(null)
        writeQueue.clear()
        assembler.reset()
        if (receiverRegistered) {
            receiverRegistered = false
            runCatching { context.unregisterReceiver(p2pReceiver) }
        }
        val activeGatt = gatt
        gatt = null
        characteristic = null
        if (activeGatt != null) {
            runCatching { activeGatt.disconnect() }
            runCatching { activeGatt.close() }
        }
        val manager = p2pManager
        val channel = p2pChannel
        p2pManager = null
        p2pChannel = null
        if (manager != null && channel != null) {
            var finished = false
            fun finish() {
                if (finished) return
                finished = true
                if (Build.VERSION.SDK_INT >= 27) runCatching { channel.close() }
            }
            main.postDelayed({ finish() }, 2500)
            runCatching {
                manager.requestGroupInfo(channel) { group ->
                    if (finished) return@requestGroupInfo
                    if (group == null || !group.isGroupOwner ||
                        !groupLease.owns(group.networkName, group.passphrase, group.`interface`)) {
                        finish()
                        return@requestGroupInfo
                    }
                    runCatching {
                        manager.removeGroup(channel, object : WifiP2pManager.ActionListener {
                            override fun onSuccess() = finish()
                            override fun onFailure(reason: Int) = finish()
                        })
                    }.onFailure { finish() }
                }
            }.onFailure { finish() }
        }
    }

    companion object {
        private const val MAX_CONNECT_ATTEMPTS = 3

        /** 投屏后蓝牙掉线最多静默重连几次，超过即判定「仪表已断开」并停止投屏。 */
        private const val LINK_LOST_ATTEMPTS = 2

        /** 恢复态单次连接窗口：比配网态的 12 秒短，断开判定要快。 */
        private const val RECOVERY_TIMEOUT_MS = 5_000L

        /** 配网态单次连接窗口：12 秒太久，三次重试要白等 36 秒，压到 6 秒。 */
        private const val CONNECT_TIMEOUT_MS = 6_000L

        /** 投屏期间的 BLE 保活间隔：4 秒实测仍会被仪表的 supervision timeout 判掉，压到 2 秒。 */
        private const val BLE_KEEP_ALIVE_MS = 2_000L
        private val random = SecureRandom()

        fun permissions(scan: Boolean): Array<String> = when {
            Build.VERSION.SDK_INT >= 33 -> if (scan) {
                arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.NEARBY_WIFI_DEVICES)
            } else {
                arrayOf(Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.NEARBY_WIFI_DEVICES)
            }
            Build.VERSION.SDK_INT >= 31 -> if (scan) {
                arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.ACCESS_FINE_LOCATION)
            } else {
                arrayOf(Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.ACCESS_FINE_LOCATION)
            }
            else -> arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }

        fun hasPermissions(context: Context, scan: Boolean): Boolean =
            permissions(scan).all { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

        private fun adapter(context: Context): BluetoothAdapter? =
            context.getSystemService(BluetoothManager::class.java)?.adapter

        private fun randomDigits(count: Int): String =
            buildString(count) { repeat(count) { append(random.nextInt(10)) } }

        private fun randomPassphrase(length: Int): String {
            val chars = "abcdefghijkmnpqrstuvwxyz23456789"
            return buildString(length) { repeat(length) { append(chars[random.nextInt(chars.length)]) } }
        }

        private fun parseNumericIpv4(ip: String): Inet4Address? {
            val parts = ip.trim().split('.')
            if (parts.size != 4) return null
            val bytes = ByteArray(4)
            for (i in 0 until 4) {
                val n = parts[i].toIntOrNull() ?: return null
                if (n !in 0..255) return null
                bytes[i] = n.toByte()
            }
            return runCatching { InetAddress.getByAddress(bytes) as? Inet4Address }.getOrNull()
        }
    }
}

