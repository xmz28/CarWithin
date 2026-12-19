package com.example.carwithin

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.NetworkCapabilities
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import java.net.Inet4Address
import java.net.InetAddress

// WifiManager.UNKNOWN_SSID is public from API 30. Earlier Android versions return the same sentinel.
private const val UNKNOWN_NETWORK = "<unknown ssid>"

internal data class Hotspot(
    val route: P2pController.Route,
    val ssid: String?,
    val bssid: String?,
    val gateway: String,
) {
    val label get() = "${ssid ?: "名称不可见"} · 仪表地址 $gateway"
    // Never remember an AP by a common gateway, SSID prefix or interface alone.
    val identity get() = hotspotIdentity(ssid, bssid, gateway)
}

internal fun hotspotIdentity(ssid: String?, bssid: String?, gateway: String): String? {
    if (ssid.isNullOrBlank() || ssid == UNKNOWN_NETWORK || gateway.isBlank()) return null
    if (bssid.isNullOrBlank()) return null
    return runCatching { Target(ssid, bssid) }.getOrNull()?.let { "$ssid/${it.mac()}/$gateway" }
}

internal fun InstrumentModel.acceptsHotspot(ssid: String?, gateway: String, requested: String?): Boolean =
    supportsAp && (!usesNamedAp || matches(ssid)) && gateway.isNotBlank() &&
        (if (usesManualGateway) !requested.isNullOrBlank() && gateway == requested
         else apGateway == null || gateway == apGateway)

// A local-only instrument network need not advertise a default route.
internal fun instrumentEndpoint(
    local: Inet4Address, prefix: Int, gateway: Inet4Address?, dhcp: Inet4Address?,
    declared: String?, configured: String?,
): Inet4Address? {
    fun valid(ip: Inet4Address) = ip.isSiteLocalAddress && Rc401Hotspot.accepts(local, ip, prefix)
    // An imported profile must never silently redirect to a router or a DHCP server.
    if (declared != null) return Rc401Hotspot.parse(declared)?.takeIf(::valid)
    if (gateway != null) return gateway.takeIf(::valid)
    return configured?.let(Rc401Hotspot::parse)?.takeIf(::valid) ?: dhcp?.takeIf(::valid)
}

private fun Int.asWifiAddress() = java.net.InetAddress.getByAddress(
    ByteArray(4) { (this ushr (8 * it)).toByte() }) as Inet4Address

@Suppress("DEPRECATION")
internal fun Context.currentHotspot(model: InstrumentModel, declared: String?, configured: String?): Hotspot? {
    if (!model.supportsAp) return null
    val cm = getSystemService(ConnectivityManager::class.java)
    val wifi = cm.allNetworks.mapNotNull { network ->
        val caps = cm.getNetworkCapabilities(network) ?: return@mapNotNull null
        if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_WIFI_P2P)) return@mapNotNull null
        val link = cm.getLinkProperties(network) ?: return@mapNotNull null
        val iface = link.interfaceName ?: return@mapNotNull null
        if (iface.contains("p2p", ignoreCase = true)) return@mapNotNull null
        Triple(network, caps, link)
    }
    // A global WifiInfo cannot identify one of several simultaneous station networks.
    val (network, caps, link) = wifi.singleOrNull() ?: return null
    val defaultRouter = link.routes.firstNotNullOfOrNull { if (it.isDefaultRoute) it.gateway as? Inet4Address else null }
    val ip = link.linkAddresses.singleOrNull { it.address is Inet4Address && it.address.isSiteLocalAddress } ?: return null
    val local = ip.address as Inet4Address
    val dhcp = if (Build.VERSION.SDK_INT >= 30) link.dhcpServerAddress as? Inet4Address else
        runCatching { applicationContext.getSystemService(WifiManager::class.java).dhcpInfo }.getOrNull()
            ?.takeIf { it.ipAddress.asWifiAddress() == local }?.serverAddress?.asWifiAddress()
    val gateway = instrumentEndpoint(local, ip.prefixLength, defaultRouter, dhcp, declared, configured)
        ?: symFallbackEndpoint(model, link, local, ip.prefixLength, wifi.size == 1)
        ?: return null
    val info = if (Build.VERSION.SDK_INT >= 29) caps.transportInfo as? WifiInfo else null
    val visible = if (info?.ssid != null && info.ssid != UNKNOWN_NETWORK) info else
        runCatching { applicationContext.getSystemService(WifiManager::class.java).connectionInfo }.getOrNull()
            ?.takeIf { wifiInfo ->
                // Do not attribute a different station's connectionInfo to this Network.
                local.address.withIndex().all { (index, byte) ->
                    ((wifiInfo.ipAddress ushr (index * 8)) and 255) == (byte.toInt() and 255)
                }
            }
    val ssid = visible?.ssid?.removeSurrounding("\"")?.takeUnless { it == UNKNOWN_NETWORK || it.isBlank() }
    val bssid = visible?.bssid
    val address = gateway.hostAddress ?: return null
    val peer = if (hotspotIdentity(ssid, bssid, address) != null) Target(ssid, bssid) else null
    // ThinkerRide discovers the display via BLE. Zeeho verifies HUName against the selected SSID.
    val route = P2pController.Route(peer, link.interfaceName, local, if (model.usesThinkerRide) null else gateway, network)
    return Hotspot(route, ssid, bssid, address)
}

/**
 * SYM Cruisym hotspots may omit a default route and leave instrumentEndpoint empty when
 * configured/DHCP server are also missing. Infer only for that model (1.2.0 adaptation).
 */
@Suppress("DEPRECATION")
private fun Context.symFallbackEndpoint(
    model: InstrumentModel,
    link: LinkProperties,
    local: Inet4Address,
    prefix: Int,
    singleWifi: Boolean,
): Inet4Address? {
    if (!model.isSymCruisym) return null
    fun valid(ip: Inet4Address) = ip.isSiteLocalAddress && ip != local && Rc401Hotspot.accepts(local, ip, prefix)
    val routeGateway = link.routes.firstNotNullOfOrNull {
        (it.gateway as? Inet4Address)?.takeIf { ip -> !ip.isAnyLocalAddress }
    }
    val dhcp = if (singleWifi) {
        runCatching { applicationContext.getSystemService(WifiManager::class.java).dhcpInfo }.getOrNull()
    } else null
    val dhcpGateways = listOfNotNull(
        dhcpIpv4(dhcp?.gateway),
        dhcpIpv4(dhcp?.serverAddress),
        dhcpIpv4(dhcp?.dns1),
    )
    return (listOfNotNull(routeGateway) + dhcpGateways + inferredGateways(local, prefix))
        .firstOrNull(::valid)
}

/** Little-endian DHCP int → Inet4Address; 0 means unset. */
internal fun dhcpIpv4(value: Int?): Inet4Address? {
    if (value == null || value == 0) return null
    return runCatching {
        InetAddress.getByAddress(
            byteArrayOf(
                (value and 0xff).toByte(),
                ((value ushr 8) and 0xff).toByte(),
                ((value ushr 16) and 0xff).toByte(),
                ((value ushr 24) and 0xff).toByte(),
            ),
        ) as Inet4Address
    }.getOrNull()
}

/** When the AP omits a default route, try same-subnet first and last usable hosts. */
internal fun inferredGateways(local: Inet4Address, prefix: Int): List<Inet4Address> {
    if (prefix !in 1..30) return emptyList()
    val bytes = local.address
    val ip = ((bytes[0].toInt() and 0xff) shl 24) or
        ((bytes[1].toInt() and 0xff) shl 16) or
        ((bytes[2].toInt() and 0xff) shl 8) or
        (bytes[3].toInt() and 0xff)
    val mask = -1 shl (32 - prefix)
    val network = ip and mask
    val size = 1L shl (32 - prefix)
    return listOf(network + 1, (network + size - 2).toInt())
        .filter { it != ip }
        .distinct()
        .mapNotNull { toInet4(it) }
}

private fun toInet4(ip: Int): Inet4Address? = runCatching {
    InetAddress.getByAddress(
        byteArrayOf(
            ((ip ushr 24) and 0xff).toByte(),
            ((ip ushr 16) and 0xff).toByte(),
            ((ip ushr 8) and 0xff).toByte(),
            (ip and 0xff).toByte(),
        ),
    ) as Inet4Address
}.getOrNull()
