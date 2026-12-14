package com.proplan.proplan_va

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.media.PlaybackParams
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Phát PCM 16-bit mono dạng stream (giọng Gemini TTS) qua channel "proplan/pcm_player".
 *
 * Thay plugin flutter_pcm_sound vì plugin dùng bộ đệm AudioTrack tối thiểu (~20–40 ms)
 * và khóa chung giữa luồng phát với lệnh feed → loa cạn dữ liệu, nghe rè.
 * Ở đây: bộ đệm ~0,5 s, luồng ghi riêng ưu tiên âm thanh, giải phóng track an toàn
 * trong chính writeLoop để không va chạm AudioTrack.write() / release().
 */
class PcmStreamPlayer(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "proplan/pcm_player")
    private val mainHandler = Handler(Looper.getMainLooper())
    private val audioManager: AudioManager? = context.getSystemService(AudioManager::class.java)
    // Có trần: Dart feed khối ≤500 ms nên 1 câu dài vài chục khối; vượt trần là bất thường.
    private val queue = LinkedBlockingQueue<ByteArray>(MAX_QUEUED_CHUNKS)
    @Volatile private var track: AudioTrack? = null
    @Volatile private var writer: Thread? = null
    private val session = AtomicInteger(0)
    // "end" được ghi nhận kể cả khi hàng đợi đầy (offer(END) trả false) → luồng
    // ghi thấy cờ này khi đã cạn hàng đợi, không chờ take() vô hạn.
    @Volatile private var endRequested = false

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
                val ok = bytes == null || bytes.isEmpty() || queue.offer(bytes)
                result.success(ok)
            }
            "end" -> {
                endRequested = true
                queue.offer(END)
                result.success(true)
            }
            "release" -> {
                release()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    /** Trả mã lượt phát (> 0), hoặc 0 nếu không mở được loa. */
    private fun setup(sampleRate: Int, speed: Float): Int {
        release()
        val minSize = AudioTrack.getMinBufferSize(
            sampleRate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minSize <= 0) return 0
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
            return 0
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                // Android 12+ mặc định đợi đầy buffer (~0,5s) mới phát → câu ngắn bị im lặng.
                // Hạ ngưỡng bắt đầu về <=1/4 buffer (tính theo frame 16-bit mono = bytes / 2).
                val minFrames = (minSize / 2).coerceAtLeast(1)
                val quarterFrames = (bufferSize / 8).coerceAtLeast(1)
                newTrack.setStartThresholdInFrames(minOf(minFrames, quarterFrames))
            } catch (_: RuntimeException) {
            }
        }
        if (speed in 0.5f..2.0f && speed != 1.0f && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                newTrack.playbackParams = PlaybackParams().setSpeed(speed).setPitch(1.0f)
            } catch (_: RuntimeException) {
                // Máy không hỗ trợ đổi tốc độ → đọc tốc độ gốc, vẫn có tiếng.
            }
        }
        val stateLock = Any()
        track = newTrack
        queue.clear()
        endRequested = false
        val mySession = session.incrementAndGet()
        writer = Thread({ writeLoop(newTrack, mySession, stateLock) }, "ProPlanPcmWriter").apply { start() }
        return mySession
    }

    private fun requestFocus(): AudioFocusRequest? {
        val am = audioManager ?: return null
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build(),
                    )
                    .build()
                am.requestAudioFocus(req)
                req
            } else {
                @Suppress("DEPRECATION")
                am.requestAudioFocus(
                    null,
                    AudioManager.STREAM_MUSIC,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
                )
                null
            }
        } catch (_: RuntimeException) {
            null
        }
    }

    private fun abandonFocus(focusRequest: AudioFocusRequest?) {
        val am = audioManager ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (focusRequest != null) am.abandonAudioFocusRequest(focusRequest)
            } else {
                @Suppress("DEPRECATION")
                am.abandonAudioFocus(null)
            }
        } catch (_: RuntimeException) {
        }
    }

    private fun writeLoop(audio: AudioTrack, mySession: Int, stateLock: Any) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
        var framesWritten = 0L
        var started = false
        var writeFailed = false
        var focusRequest: AudioFocusRequest? = null
        try {
            while (mySession == session.get() && !Thread.currentThread().isInterrupted) {
                val chunk = queue.poll(POLL_MS, TimeUnit.MILLISECONDS)
                if (chunk == null) {
                    if (endRequested) break
                    continue
                }
                if (chunk === END) break
                if (!started) {
                    synchronized(stateLock) {
                        if (mySession != session.get() || Thread.currentThread().isInterrupted) return
                        focusRequest = requestFocus()
                        audio.play()
                        started = true
                    }
                }
                var offset = 0
                while (offset < chunk.size && mySession == session.get() && !Thread.currentThread().isInterrupted) {
                    val step = minOf(WRITE_SLICE_BYTES, chunk.size - offset)
                    val n = audio.write(chunk, offset, step, AudioTrack.WRITE_BLOCKING)
                    if (n < 0) {
                        writeFailed = true
                        break
                    }
                    if (n == 0) break
                    offset += n
                }
                // Chỉ đếm phần loa nhận thật; write lỗi mà vẫn cộng thì vòng chờ dưới không bao giờ xong.
                framesWritten += offset / 2
                if (writeFailed) break
            }
            if (writeFailed) {
                if (mySession == session.get()) {
                    mainHandler.post {
                        if (mySession == session.get()) channel.invokeMethod("onError", mySession)
                    }
                }
                return
            }
            // Gọi stop() khi hết dữ liệu để Android đẩy nốt phần đệm cuối (< 500 ms) ra loa.
            if (started && mySession == session.get() && !Thread.currentThread().isInterrupted) {
                synchronized(stateLock) {
                    if (mySession == session.get() && !Thread.currentThread().isInterrupted) {
                        try {
                            audio.stop()
                        } catch (_: IllegalStateException) {
                        }
                    }
                }
                var lastHead = -1L
                var stalledMs = 0L
                while (mySession == session.get() && !Thread.currentThread().isInterrupted) {
                    val head = audio.playbackHeadPosition.toLong() and 0xFFFFFFFFL
                    if (head >= framesWritten) break
                    if (head == lastHead) {
                        stalledMs += 20
                        if (stalledMs >= STALL_MS) break
                    } else {
                        lastHead = head
                        stalledMs = 0
                    }
                    Thread.sleep(20)
                }
            }
            if (mySession == session.get()) {
                mainHandler.post {
                    // Kiểm lại trên luồng chính: release()/setup() có thể chen vào trước khi chạy.
                    if (mySession == session.get()) channel.invokeMethod("onDrained", mySession)
                }
            }
        } catch (_: InterruptedException) {
            // release() giữa chừng.
        } catch (_: IllegalStateException) {
            // AudioTrack đã bị dừng/nhả.
        } finally {
            abandonFocus(focusRequest)
            // Luôn nhả AudioTrack từ chính writer thread để không bao giờ race với write().
            try {
                audio.release()
            } catch (_: Throwable) {
            }
        }
    }

    fun release() {
        session.incrementAndGet()
        val oldWriter = writer
        val oldTrack = track
        writer = null
        track = null
        oldWriter?.interrupt()
        queue.clear()
        // pause()+flush() để write(WRITE_BLOCKING) thoát ngay mà không block UI thread bằng join().
        // writeLoop().finally chịu trách nhiệm audio.release() an toàn.
        oldTrack?.let {
            try {
                it.pause()
                it.flush()
            } catch (_: IllegalStateException) {
            }
            if (oldWriter == null) {
                try {
                    it.release()
                } catch (_: Throwable) {
                }
            }
        }
    }

    companion object {
        private val END = ByteArray(0)
        private const val MAX_QUEUED_CHUNKS = 512
        private const val WRITE_SLICE_BYTES = 4096
        private const val STALL_MS = 1500L
        private const val POLL_MS = 50L
    }
}
