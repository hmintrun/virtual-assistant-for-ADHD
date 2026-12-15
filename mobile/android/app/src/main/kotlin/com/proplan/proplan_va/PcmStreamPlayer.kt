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
 * Ở đây: bộ đệm ~0,5 s, luồng ghi riêng ưu tiên âm thanh, trạng thái theo từng session
 * cô lập bằng khóa riêng để pause()/flush()/release() không bao giờ va chạm giữa 2 lượt.
 */
class PcmStreamPlayer(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private class PlaybackSession(
        val id: Int,
        val track: AudioTrack,
    ) {
        val stateLock = Any()
        // Có trần: Dart feed khối <=500 ms nên 1 câu dài vài chục khối; vượt trần là bất thường.
        val queue = LinkedBlockingQueue<ByteArray>(MAX_QUEUED_CHUNKS)
        @Volatile var endRequested = false
        @Volatile var released = false
        @Volatile var writer: Thread? = null
        var focusRequest: AudioFocusRequest? = null
        var focusGranted = false
        var legacyFocusGranted = false
    }

    private val channel = MethodChannel(messenger, "proplan/pcm_player")
    private val mainHandler = Handler(Looper.getMainLooper())
    private val audioManager: AudioManager? = context.getSystemService(AudioManager::class.java)
    private val sessionSeq = AtomicInteger(0)
    @Volatile private var active: PlaybackSession? = null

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
                val s = active
                if (s == null || s.released || s.id != sessionSeq.get()) {
                    result.success(false)
                    return
                }
                val bytes = call.argument<ByteArray>("bytes")
                val ok = bytes == null || bytes.isEmpty() || s.queue.offer(bytes)
                result.success(ok)
            }
            "end" -> {
                val s = active
                if (s != null && !s.released) {
                    s.endRequested = true
                    s.queue.offer(END)
                }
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
        // ~0,5 s đệm trong loa (tối thiểu 4 lần mức min), làm chẵn theo frame 16-bit (2 bytes).
        val bufferSize = maxOf(minSize * 4, sampleRate * 2 / 2) and 1.inv()
        if (bufferSize <= 0) return 0
        val newTrack = try {
            AudioTrack.Builder()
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
        } catch (_: RuntimeException) {
            return 0
        }
        if (newTrack.state != AudioTrack.STATE_INITIALIZED) {
            try {
                newTrack.release()
            } catch (_: Throwable) {
            }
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
        val mySession = sessionSeq.incrementAndGet()
        val playbackSession = PlaybackSession(mySession, newTrack)
        active = playbackSession
        playbackSession.writer = Thread({ writeLoop(playbackSession) }, "ProPlanPcmWriter").apply { start() }
        return mySession
    }

    private fun requestFocus(s: PlaybackSession): Boolean {
        val am = audioManager ?: return true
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
                val res = am.requestAudioFocus(req)
                if (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                    s.focusRequest = req
                    s.focusGranted = true
                    true
                } else {
                    false
                }
            } else {
                @Suppress("DEPRECATION")
                val res = am.requestAudioFocus(
                    null,
                    AudioManager.STREAM_MUSIC,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
                )
                if (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                    s.legacyFocusGranted = true
                    true
                } else {
                    false
                }
            }
        } catch (_: RuntimeException) {
            true
        }
    }

    private fun abandonFocus(s: PlaybackSession) {
        val am = audioManager ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val req = s.focusRequest
                s.focusRequest = null
                if (s.focusGranted && req != null) {
                    s.focusGranted = false
                    am.abandonAudioFocusRequest(req)
                }
            } else if (s.legacyFocusGranted) {
                s.legacyFocusGranted = false
                @Suppress("DEPRECATION")
                am.abandonAudioFocus(null)
            }
        } catch (_: RuntimeException) {
        }
    }

    private fun postError(s: PlaybackSession) {
        if (s.released || s.id != sessionSeq.get()) return
        mainHandler.post {
            if (!s.released && s.id == sessionSeq.get()) {
                channel.invokeMethod("onError", s.id)
            }
        }
    }

    private fun writeLoop(s: PlaybackSession) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
        val audio = s.track
        var framesWritten = 0L
        var started = false
        var writeFailed = false
        try {
            while (!s.released && s.id == sessionSeq.get() && !Thread.currentThread().isInterrupted) {
                val chunk = s.queue.poll(POLL_MS, TimeUnit.MILLISECONDS)
                if (chunk == null) {
                    if (s.endRequested) break
                    continue
                }
                if (chunk === END) break
                if (!started) {
                    var denied = false
                    synchronized(s.stateLock) {
                        if (s.released || s.id != sessionSeq.get() || Thread.currentThread().isInterrupted) {
                            return
                        }
                        if (!requestFocus(s)) {
                            denied = true
                        } else {
                            audio.play()
                            started = true
                        }
                    }
                    if (denied) {
                        writeFailed = true
                        break
                    }
                }
                var offset = 0
                while (offset < chunk.size && !s.released && s.id == sessionSeq.get() && !Thread.currentThread().isInterrupted) {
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
                postError(s)
                return
            }
            // Gọi stop() khi hết dữ liệu để Android đẩy nốt phần đệm cuối (< 500 ms) ra loa.
            if (started && !s.released && s.id == sessionSeq.get() && !Thread.currentThread().isInterrupted) {
                synchronized(s.stateLock) {
                    if (!s.released && s.id == sessionSeq.get() && !Thread.currentThread().isInterrupted) {
                        try {
                            audio.stop()
                        } catch (_: IllegalStateException) {
                        }
                    }
                }
                var lastHead = -1L
                var stalledMs = 0L
                while (!s.released && s.id == sessionSeq.get() && !Thread.currentThread().isInterrupted) {
                    val head = audio.playbackHeadPosition.toLong() and 0xFFFFFFFFL
                    if (head >= framesWritten) break
                    if (head == lastHead) {
                        stalledMs += 20
                        val stallCap = if (head > 0L) ACTIVE_STALL_MS else STALL_MS
                        if (stalledMs >= stallCap) break
                    } else {
                        lastHead = head
                        stalledMs = 0
                    }
                    Thread.sleep(20)
                }
            }
            if (!s.released && s.id == sessionSeq.get()) {
                mainHandler.post {
                    // Kiểm lại trên luồng chính: release()/setup() có thể chen vào trước khi chạy.
                    if (!s.released && s.id == sessionSeq.get()) {
                        channel.invokeMethod("onDrained", s.id)
                    }
                }
            }
        } catch (_: InterruptedException) {
            // release() giữa chừng.
        } catch (_: RuntimeException) {
            // AudioTrack / HAL lỗi giữa chừng → báo ngay về Dart, tránh chờ timeout tới hếtduration+12s.
            postError(s)
        } finally {
            abandonFocus(s)
            // Luôn nhả AudioTrack dưới stateLock để không bao giờ race với release()'s pause()/flush().
            synchronized(s.stateLock) {
                s.released = true
                if (active === s) active = null
                try {
                    audio.release()
                } catch (_: Throwable) {
                }
            }
        }
    }

    fun release() {
        sessionSeq.incrementAndGet()
        val old = active ?: return
        active = null
        synchronized(old.stateLock) {
            if (old.released) return
            old.released = true
            old.writer?.interrupt()
            old.queue.clear()
            // pause()+flush() để write(WRITE_BLOCKING) thoát ngay mà không block UI thread bằng join().
            // writeLoop().finally chịu trách nhiệm audio.release() dưới cùng stateLock.
            try {
                old.track.pause()
                old.track.flush()
            } catch (_: IllegalStateException) {
            }
            if (old.writer == null) {
                try {
                    old.track.release()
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
        private const val ACTIVE_STALL_MS = 350L
        private const val POLL_MS = 50L
    }
}
