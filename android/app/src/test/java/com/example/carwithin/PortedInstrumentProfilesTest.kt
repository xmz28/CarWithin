package com.example.carwithin

import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PortedInstrumentProfilesTest {
    @Test
    fun travel23UsesAlignedGeometryAndItsOwnEncoderField() {
        val request = ByteBuffer.allocate(12).order(ByteOrder.LITTLE_ENDIAN)
            .putShort(450).putShort(834).putInt(25).putInt(2).array()
        val reply = TailingConnection.travel23CaptureReply(request)
        val decoded = ByteBuffer.wrap(reply).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(8, reply.size)
        assertEquals(0, decoded.int)
        assertEquals(448, decoded.short.toInt())
        assertEquals(832, decoded.short.toInt())
    }

    @Test
    fun newEasyConnProfilesSelectTheirOwnNegotiation() {
        val haojue = requireNotNull(InstrumentModel.HAOJUE_UFR150_VVL.profile)
        val qianjiang = requireNotNull(InstrumentModel.QJ_SAI_600_RS.profile)
        assertTrue(haojue.ufr150Vvl())
        assertEquals("com.steelmate.hjcnmoto", haojue.pxcPackage("fallback"))
        assertTrue(qianjiang.qj600Rs())
        assertEquals(800 to 480, qianjiang.width() to qianjiang.height())
        assertTrue(InstrumentModel.KOVE_800X_TRAVEL_2023.profile?.travel23() == true)
    }

    @Test
    fun zontesCaptureRequiresTheCurrentIdentityAndReturnsAnEightByteReply() {
        val signed = byteArrayOf(1, 2, 3)
        val body = ByteBuffer.allocate(32).order(ByteOrder.LITTLE_ENDIAN)
            .putShort(800).putShort(384).putInt(30).putInt(5).array() +
            Base64.getEncoder().encode(signed) + byteArrayOf(0)
        val response = TailingConnection.zontes150DCaptureReply(body, signed)
        val decoded = ByteBuffer.wrap(response).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(8, response.size)
        assertEquals(2, decoded.int)
        assertEquals(800, decoded.short.toInt())
        assertEquals(384, decoded.short.toInt())
    }

    @Test(expected = IOException::class)
    fun zontesCaptureRejectsAnotherAttemptsIdentity() {
        val body = ByteArray(32) + Base64.getEncoder().encode(byteArrayOf(1, 2, 3))
        TailingConnection.zontes150DCaptureReply(body, byteArrayOf(1, 2, 4))
    }

    @Test
    fun zeehoAliasesKeepTheirOwnProfilesAndRejectNinebotName() {
        val ae6 = InstrumentModel.ZEEHO_AE6
        val qianjiang = InstrumentModel.QJ_SAISA_450

        assertTrue(requireNotNull(ae6.profile).acceptsMediaSize(2048, 968))
        assertEquals(StreamProfile.Transport.ZEEHO_SE_PLUS_TCP, qianjiang.profile?.transport())
        assertFalse(ae6.matches("DIRECT-9c4hIpQe5"))
        assertFalse(qianjiang.matches("DIRECT-9c4hIpQe5"))
    }

    @Test
    fun reusedTransportsCarryTheNewDashboardsNativeGeometry() {
        for ((model, size) in listOf(
            InstrumentModel.KOVE_450_RALLY to (1280 to 640),
            InstrumentModel.KOVE_800X to (600 to 1024),
            InstrumentModel.BENELLI_552X_2024 to (800 to 480),
        )) {
            val profile = requireNotNull(model.profile)
            assertEquals(size, profile.width() to profile.height())
        }
        assertTrue(InstrumentModel.KOVE_450_RALLY.usesThinkerRide)
        assertTrue(InstrumentModel.KOVE_800X.usesThinkerRide)
        assertEquals(StreamProfile.Transport.EASYCONN_TCP, InstrumentModel.BENELLI_552X_2024.profile?.transport())
    }
}
