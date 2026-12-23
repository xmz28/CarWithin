package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.Inet4Address
import java.net.InetAddress

class SymCruisym250Test {
    @Test
    fun cruisym250ProfileUsesCurrentWifiWithoutMotoFun() {
        val model = InstrumentModel.SYM_CRUISYM_250_2026
        val profile = requireNotNull(model.profile)

        assertEquals(StreamProfile.Transport.YUNMO_TCP, profile.transport())
        assertEquals(StreamProfile.Codec.JPEG, profile.codec())
        assertEquals(StreamProfile.Scale.STRETCH, profile.scale())
        assertFalse(profile.easyConn())
        assertEquals(800 to 352, profile.width() to profile.height())
        assertEquals(10, profile.fps())
        assertEquals(1_500_000, profile.bitrate())
        assertEquals(90, profile.jpegQuality())
        assertEquals("九号 4.3 寸 JPEG（测试）", profile.label())
        assertEquals(
            proportionalCanvasSize(800, 352, forceLandscape = false),
            resolveCarLifeCanvas(CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL, model, 1220, 2712),
        )

        assertNull(model.apGateway)
        assertTrue(model.supportsAp)
        assertFalse(model.usesNamedAp)
        assertFalse(model.usesManualGateway)
        assertFalse(model.preferGateway)
        assertTrue(model.isSymCruisym)
        assertEquals("仪表热点（AP）直连", model.connectionMethod)
        assertTrue(model.title.contains("三阳"))
        assertTrue(model.title.contains("巡弋250"))
        assertFalse(model.title.contains("Yunmo", ignoreCase = true))
        assertFalse(model.matches(null))
        assertEquals(profile, StreamProfile.decode(profile.encode()))
    }

    @Test
    fun dhcpIpv4SkipsUnsetAndParsesLittleEndian() {
        assertNull(dhcpIpv4(null))
        assertNull(dhcpIpv4(0))
        // 192.168.4.1 in little-endian DHCP layout
        assertEquals("192.168.4.1", dhcpIpv4(0x0104a8c0)!!.hostAddress)
    }

    @Test
    fun inferredGatewaysPreferSameSubnetEnds() {
        val local = InetAddress.getByName("192.168.4.20") as Inet4Address
        assertEquals(
            listOf("192.168.4.1", "192.168.4.254"),
            inferredGateways(local, 24).map { it.hostAddress },
        )
    }
}
