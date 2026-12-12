package com.example.carwithin

import java.nio.ByteBuffer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class CarLifeAudioTest {
    @Test
    fun invalidFormatDiscardsPcmUntilValidFormatRecovers() {
        val browser = BrowserAudioFeed()
        val packets = browser.join()
        val audio = CarLifeAudio(browser, navigation = false)

        try {
            val pcm = byteArrayOf(1, 2, 3, 4)
            audio.configure(44100, 2, 16)
            audio.accept(pcm, aac = false)
            assertEquals(44100, ByteBuffer.wrap(checkNotNull(packets.poll())).int)

            audio.configure(44100, 2, 8)
            audio.accept(pcm, aac = false)
            assertNull("Invalid configuration must discard PCM", packets.poll())

            audio.configure(16000, 1, 16)
            audio.accept(pcm, aac = false)
            val packet = ByteBuffer.wrap(checkNotNull(packets.poll()))
            assertEquals(16000, packet.int)
            assertEquals(1, packet.int)
            assertEquals(pcm.size, packet.int)
            assertArrayEquals(pcm, ByteArray(packet.remaining()).also { packet.get(it) })
        } finally {
            audio.close()
            browser.leave(packets)
        }
    }
}
