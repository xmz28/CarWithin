package com.example.carwithin

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.example.carwithin.vendor.carlife.CarLifeLink

/**
 * 播放 CarLife MEDIA(9240) 与 TTS(9241) 通道传来的 PCM 音频流。
 *
 * 注意：同机运行 Jovi InCar / Car+ 等车联组件时，系统会注册 REMOTE_SUBMIX 劫持默认 USAGE_MEDIA，
 * 若不指定物理输出设备，AudioTrack 会被再次路由回 REMOTE_SUBMIX 导致无声与回环。
 * 因此显式通过 setPreferredDevice() 选择真实物理输出（蓝牙 A2DP > 有线/USB > 手机扬声器）。
 */
internal class CarLifeAudioPlayer(
    context: Context,
    private val onLog: (String) -> Unit,
) {
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var deviceCallbackRegistered = false

    private class Slot(val tts: Boolean) {
        var track: AudioTrack? = null
        var sampleRate = 0
        var channelMask = 0
        var encoding = 0
        var writeCount = 0L
    }

    private val mediaSlot = Slot(tts = false)
    private val ttsSlot = Slot(tts = true)

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = applyPreferredRoute()
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = applyPreferredRoute()
    }

    init {
        audioManager?.registerAudioDeviceCallback(deviceCallback, mainHandler)
        deviceCallbackRegistered = audioManager != null
    }

    fun init(tts: Boolean, rawSampleRate: Int, rawChannelConfig: Int, rawSampleFormat: Int) {
        val slot = if (tts) ttsSlot else mediaSlot
        val sr = rawSampleRate.takeIf { it in 8000..96000 } ?: if (tts) 16000 else 48000
        val ch = when (rawChannelConfig) {
            1, AudioFormat.CHANNEL_OUT_MONO -> AudioFormat.CHANNEL_OUT_MONO
            2, AudioFormat.CHANNEL_OUT_STEREO -> AudioFormat.CHANNEL_OUT_STEREO
            else -> if (tts) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
        }
        val enc = when (rawSampleFormat) {
            8, AudioFormat.ENCODING_PCM_8BIT -> AudioFormat.ENCODING_PCM_8BIT
            16, AudioFormat.ENCODING_PCM_16BIT -> AudioFormat.ENCODING_PCM_16BIT
            else -> AudioFormat.ENCODING_PCM_16BIT
        }
        synchronized(slot) {
            prepareLocked(slot, sr, ch, enc)
        }
    }

    fun write(tts: Boolean, pcm: ByteArray) {
        if (pcm.isEmpty()) return
        val slot = if (tts) ttsSlot else mediaSlot
        synchronized(slot) {
            if (slot.track == null) {
                prepareLocked(
                    slot,
                    if (tts) 16000 else 48000,
                    if (tts) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO,
                    AudioFormat.ENCODING_PCM_16BIT,
                )
            }
            val t = slot.track ?: return
            if (t.playState != AudioTrack.PLAYSTATE_PLAYING) {
                runCatching { t.play() }
            }
            val written = runCatching { t.write(pcm, 0, pcm.size, AudioTrack.WRITE_BLOCKING) }.getOrElse { -999 }
            slot.writeCount++
            if (slot.writeCount <= 2 || slot.writeCount % 500L == 0L) {
                val routed = runCatching { t.routedDevice?.let { "${it.type}(${it.id})" } }.getOrNull() ?: "none"
                android.util.Log.i("CarLifeAudio", "${if (tts) "TTS" else "MEDIA"} write#${slot.writeCount} out=$written routed=$routed")
            }
        }
    }

    fun control(tts: Boolean, messageId: Int) {
        val slot = if (tts) ttsSlot else mediaSlot
        synchronized(slot) {
            val t = slot.track ?: return
            when (messageId) {
                CarLifeLink.MSG_MEDIA_STOP,
                CarLifeLink.MSG_MEDIA_PAUSE,
                CarLifeLink.MSG_TTS_STOP -> runCatching {
                    t.pause()
                    t.flush()
                }
                CarLifeLink.MSG_MEDIA_RESUME_PLAY -> runCatching {
                    t.play()
                }
            }
        }
    }

    fun release() {
        if (deviceCallbackRegistered) {
            runCatching { audioManager?.unregisterAudioDeviceCallback(deviceCallback) }
            deviceCallbackRegistered = false
        }
        releaseSlot(mediaSlot)
        releaseSlot(ttsSlot)
    }

    private fun pickPhysicalOutputDevice(): AudioDeviceInfo? {
        val outputs = audioManager?.getDevices(AudioManager.GET_DEVICES_OUTPUTS) ?: return null
        fun findFirst(vararg types: Int): AudioDeviceInfo? =
            outputs.firstOrNull { dev -> types.any { it == dev.type } }

        val bleTypes = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            intArrayOf(
                AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
                AudioDeviceInfo.TYPE_BLE_HEADSET,
                AudioDeviceInfo.TYPE_BLE_SPEAKER,
            )
        } else {
            intArrayOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP)
        }
        return findFirst(*bleTypes)
            ?: findFirst(
                AudioDeviceInfo.TYPE_WIRED_HEADSET,
                AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                AudioDeviceInfo.TYPE_USB_HEADSET,
                AudioDeviceInfo.TYPE_USB_DEVICE,
            )
            ?: findFirst(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
    }

    private fun applyPreferredRoute() {
        val target = pickPhysicalOutputDevice() ?: return
        listOf(mediaSlot, ttsSlot).forEach { slot ->
            synchronized(slot) {
                slot.track?.setPreferredDevice(target)
            }
        }
        android.util.Log.i("CarLifeAudio", "切换物理音频输出：${deviceLabel(target)}")
    }

    private fun deviceLabel(dev: AudioDeviceInfo): String {
        val kind = when (dev.type) {
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "蓝牙音响/耳机"
            AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "有线耳机"
            AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_USB_DEVICE -> "USB 音频"
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "手机扬声器"
            else -> "设备#${dev.type}"
        }
        return "$kind(id=${dev.id}, ${dev.productName})"
    }

    private fun prepareLocked(slot: Slot, sr: Int, ch: Int, enc: Int) {
        val existing = slot.track
        if (existing != null && slot.sampleRate == sr && slot.channelMask == ch && slot.encoding == enc) {
            pickPhysicalOutputDevice()?.let { existing.setPreferredDevice(it) }
            runCatching {
                existing.flush()
                existing.play()
            }
            return
        }
        releaseTrack(existing)
        slot.track = null
        val minBuf = AudioTrack.getMinBufferSize(sr, ch, enc)
        if (minBuf <= 0) {
            onLog("音频参数不受支持(${if (slot.tts) "TTS" else "MEDIA"}): ${sr}Hz ch=$ch enc=$enc")
            return
        }
        val usage = if (slot.tts) {
            AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE
        } else {
            AudioAttributes.USAGE_MEDIA
        }
        val contentType = if (slot.tts) {
            AudioAttributes.CONTENT_TYPE_SPEECH
        } else {
            AudioAttributes.CONTENT_TYPE_MUSIC
        }
        val track = runCatching {
            AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(usage)
                        .setContentType(contentType)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setSampleRate(sr)
                        .setChannelMask(ch)
                        .setEncoding(enc)
                        .build()
                )
                .setBufferSizeInBytes(minBuf * 2)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
        }.getOrElse {
            onLog("创建音频播放失败(${if (slot.tts) "TTS" else "MEDIA"}): ${it.message}")
            return
        }
        val target = pickPhysicalOutputDevice()
        if (target != null) {
            track.setPreferredDevice(target)
        }
        slot.track = track
        slot.sampleRate = sr
        slot.channelMask = ch
        slot.encoding = enc
        slot.writeCount = 0
        runCatching { track.play() }
        val chName = if (ch == AudioFormat.CHANNEL_OUT_MONO) "单声道" else "立体声"
        val devDesc = target?.let { deviceLabel(it) } ?: "默认"
        onLog("CarLife ${if (slot.tts) "TTS" else "MEDIA"} 音频就绪：${sr}Hz $chName → $devDesc")
    }

    private fun releaseSlot(slot: Slot) {
        synchronized(slot) {
            releaseTrack(slot.track)
            slot.track = null
            slot.sampleRate = 0
        }
    }

    private fun releaseTrack(track: AudioTrack?) {
        if (track == null) return
        runCatching { track.pause() }
        runCatching { track.flush() }
        runCatching { track.release() }
    }
}
