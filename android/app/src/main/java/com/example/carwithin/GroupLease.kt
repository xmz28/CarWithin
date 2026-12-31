package com.example.carwithin

import android.content.Context
import java.security.MessageDigest

/**
 * 只认「本应用自己建的组」。
 *
 * 进程内先看内存租约；重启后看持久化的历史租约（ssid + 口令指纹 + 接口）。
 * 绝不因为手机恰好是组主、或组名像 DIRECT-EC- 就认领——那只是猜测，
 * 手机作为客户端时也可能看到空的 clientList，据此拆除会打断原厂应用或其他车辆（PR #436 review 第 1 点）。
 */
internal class GroupLease(context: Context? = null) {
    private val prefs = context?.getSharedPreferences("easyconn_group_lease", Context.MODE_PRIVATE)

    private var created = false
    private var name: String? = null
    private var secretHash: String? = null
    private var iface: String? = null

    init {
        restore()
    }

    fun created(ssid: String? = null, password: String? = null) {
        created = true
        name = ssid
        secretHash = password?.takeIf { it.isNotBlank() }?.let { hash(it) }
        remember(ssid, password)
    }

    fun confirm(ssid: String, password: String, device: String): Boolean {
        if (!created || ssid.isBlank() || password.isBlank() || device.isBlank()) return false
        val digest = hash(password)
        if (name != null && (name != ssid || secretHash != digest)) return false
        if (iface != null && iface != device) return false
        name = ssid
        secretHash = digest
        iface = device
        remember(ssid, password)
        return true
    }

    fun owns(ssid: String?, password: String?, device: String?): Boolean {
        if (ssid.isNullOrBlank()) return false
        // 有些 ROM 从 requestGroupInfo 读不回组主口令（返回空串），此时靠「组名」认：
        // 组名是本应用随机生成并落盘的串，不是靠 DIRECT-EC- 前缀猜。
        if (password.isNullOrBlank()) return ownsByName(ssid, device)
        val digest = hash(password)
        if (created && name == ssid && secretHash == digest && (iface == null || device.isNullOrBlank() || iface == device)) {
            return true
        }
        return historical(ssid, digest, device)
    }

    /** 只按组名 + 接口核对，用于口令读不回来的 ROM。 */
    fun ownsByName(ssid: String, device: String?): Boolean {
        if (ssid.isBlank()) return false
        if (created && name == ssid && (iface == null || device.isNullOrBlank() || iface == device)) return true
        return parse().any { (savedName, _, savedIface) ->
            savedName == ssid && (device.isNullOrBlank() || savedIface.isBlank() || savedIface == device)
        }
    }

    /** 本应用建过、且没被删掉的组名集合，供界面/日志说明用。 */
    fun knownNames(): List<String> = parse().map { it.first }.distinct()

    // ---- 持久化：最多记 8 条历史租约，重启后仍能认回自己上一次留下的组 ----

    private fun restore() {
        val first = parse().firstOrNull() ?: return
        created = true
        name = first.first
        secretHash = first.second
        iface = first.third.ifBlank() { null }
    }

    private fun remember(ssid: String?, password: String?) {
        val prefs = prefs ?: return
        if (ssid.isNullOrBlank() || password.isNullOrBlank()) return
        val entry = Triple(ssid, hash(password), iface.orEmpty())
        val kept = (listOf(entry) + parse().filter { it.first != ssid }).take(MAX_LEASES)
        prefs.edit().putString(KEY, kept.joinToString("\n") { "${it.first}\t${it.second}\t${it.third}" }).apply()
    }

    private fun historical(ssid: String, digest: String, device: String?): Boolean =
        parse().any { (name, secret, savedIface) ->
            name == ssid && secret == digest &&
                (device.isNullOrBlank() || savedIface.isBlank() || savedIface == device)
        }

    private fun parse(): List<Triple<String, String, String>> {
        val raw = prefs?.getString(KEY, null).orEmpty()
        if (raw.isBlank()) return emptyList()
        return raw.split('\n').mapNotNull { line ->
            val parts = line.split('\t')
            if (parts.size < 2 || parts[0].isBlank() || parts[1].isBlank()) return@mapNotNull null
            Triple(parts[0], parts[1], parts.getOrNull(2).orEmpty())
        }
    }

    private fun hash(text: String): String =
        MessageDigest.getInstance("SHA-256").digest(text.toByteArray())
            .joinToString("") { "%02x".format(it) }
            .take(32)

    private companion object {
        const val KEY = "leases"
        const val MAX_LEASES = 8
    }
}
