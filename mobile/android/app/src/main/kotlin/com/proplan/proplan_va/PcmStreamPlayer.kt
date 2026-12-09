package com.proplan.proplan_va

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.PlaybackParams
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.LinkedBlockingQueue

/**
 * Phát PCM 16-bit mono dạng stream (giọng Gemini TTS) qua channel "proplan/pcm_player".
 *
 * Thay plugin flutter_pcm_sound vì plugin dùng bộ đệm AudioTrack tối thiểu (~20–40 ms)
 * và khóa chung giữa luồng phát với lệnh feed → loa cạn dữ liệu, nghe rè.
 * Ở đây: bộ đệm ~0,5 s, luồng ghi riêng ưu tiên âm thanh, hàng đợi không khóa chung.
 *
 * Dart: setup(sampleRate, speed) → feed(bytes)… → end() → nhận "onDrained" → release().
 * speed < 1 đọc chậm lại nhưng giữ nguyên cao độ (time-stretch của AudioTrack).
 */
class PcmStreamPlayer(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "proplan/pcm_player")
    private val mainHandler = Handler(Looper.getMainLooper())
    private val queue = LinkedBlockingQueue<ByteArray>()
    private var track: AudioTrack? = null
    private var writer: Thread? = null
    private var session = 0

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setup" -> {
                val rate = call.argument<Int>("sampleRate") ?: 24000
                val speed = (call.argument<Double>("speed") ?: 1.0).toFloat()
                result.success(setup(rate, speed))
            }
            "feed" -> {
                val bytes = call.argument<ByteArray>("bytes")
                if (bytes != null && bytes.isNotEmpty()) queue.put(bytes)
                result.success(true)
            }
            "end" -> {
                queue.put(END)
                result.success(true)
            }
            "release" -> {
                release()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun setup(sampleRate: Int, speed: Float): Boolean {
        release()
        val minSize = AudioTrack.getMinBufferSize(
            sampleRate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minSize <= 0) return false
        // ~0,5 s đệm trong loa (tối thiểu 4 lần mức min) → luồng ghi chậm chút không bị cạn.
        val bufferSize = maxOf(minSize * 4, sampleRate * 2 / 2)
        val newTrack = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build(),
            )
            .setBufferSizeInBytes(bufferSize)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        if (newTrack.state != AudioTrack.STATE_INITIALIZED) {
            newTrack.release()
            return false
        }
        if (speed in 0.5f..2.0f && speed != 1.0f && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                newTrack.playbackParams = PlaybackParams().setSpeed(speed).setPitch(1.0f)
            } catch (_: IllegalArgumentException) {
                // Máy không hỗ trợ đổi tốc độ → đọc tốc độ gốc, vẫn có tiếng.
            }
        }
        track = newTrack
        queue.clear()
        val mySession = ++session
        writer = Thread({ writeLoop(newTrack, mySession) }, "ProPlanPcmWriter").apply { start() }
        return true
    }

    private fun writeLoop(audio: AudioTrack, mySession: Int) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
        var framesWritten = 0L
        var started = false
        try {
            while (true) {
                val chunk = queue.take()
                if (chunk === END) break
                if (!started) {
                    audio.play()
                    started = true
                }
                var offset = 0
                while (offset < chunk.size) {
                    val n = audio.write(chunk, offset, chunk.size - offset, AudioTrack.WRITE_BLOCKING)
                    if (n <= 0) break
                    offset += n
                }
                framesWritten += chunk.size / 2
            }
            // Chờ loa phát hết phần đã ghi rồi mới báo xong (không cắt cụt câu cuối).
            if (started) {
                while (!Thread.currentThread().isInterrupted &&
                    (audio.playbackHeadPosition.toLong() and 0xFFFFFFFFL) < framesWritten
                ) {
                    Thread.sleep(20)
                }
            }
            if (mySession == session) mainHandler.post { channel.invokeMethod("onDrained", null) }
        } catch (_: InterruptedException) {
            // release() giữa chừng.
        } catch (_: IllegalStateException) {
            // AudioTrack đã bị nhả.
        }
    }

    fun release() {
        session++
        writer?.interrupt()
        writer = null
        queue.clear()
        track?.let {
            try {
                it.pause()
                it.flush()
            } catch (_: IllegalStateException) {
            }
            it.release()
        }
        track = null
    }

    companion object {
        private val END = ByteArray(0)
    }
}
