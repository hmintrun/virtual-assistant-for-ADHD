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
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Phát PCM 16-bit mono dạng stream (giọng Gemini TTS) qua channel "proplan/pcm_player".
 *
 * Thay plugin flutter_pcm_sound vì plugin dùng bộ đệm AudioTrack tối thiểu (~20–40 ms)
 * và khóa chung giữa luồng phát với lệnh feed → loa cạn dữ liệu, nghe rè.
 * Ở đây: bộ đệm ~0,5 s, luồng ghi riêng ưu tiên âm thanh, hàng đợi không khóa chung.
 *
 * Dart: setup(sampleRate, speed) → trả mã lượt (0 = lỗi) → feed(bytes)… → end() →
 * nhận "onDrained" kèm mã lượt (Dart bỏ qua mã cũ) → release().
 * speed < 1 đọc chậm lại nhưng giữ nguyên cao độ (time-stretch của AudioTrack).
 */
class PcmStreamPlayer(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "proplan/pcm_player")
    private val mainHandler = Handler(Looper.getMainLooper())
    // Có trần: Dart feed khối ≥200 ms nên 1 câu dài vài chục khối; vượt trần là bất thường.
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
        if (speed in 0.5f..2.0f && speed != 1.0f && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                newTrack.playbackParams = PlaybackParams().setSpeed(speed).setPitch(1.0f)
            } catch (_: IllegalArgumentException) {
                // Máy không hỗ trợ đổi tốc độ → đọc tốc độ gốc, vẫn có tiếng.
            }
        }
        track = newTrack
        queue.clear()
        endRequested = false
        val mySession = session.incrementAndGet()
        writer = Thread({ writeLoop(newTrack, mySession) }, "ProPlanPcmWriter").apply { start() }
        return mySession
    }

    private fun writeLoop(audio: AudioTrack, mySession: Int) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
        var framesWritten = 0L
        var started = false
        try {
            while (mySession == session.get()) {
                val chunk = queue.poll(POLL_MS, TimeUnit.MILLISECONDS)
                if (chunk == null) {
                    if (endRequested) break
                    continue
                }
                if (chunk === END) break
                if (!started) {
                    // release() vừa chen vào → không play() trên track sắp bị nhả.
                    if (Thread.currentThread().isInterrupted) return
                    audio.play()
                    started = true
                }
                var offset = 0
                while (offset < chunk.size) {
                    val n = audio.write(chunk, offset, chunk.size - offset, AudioTrack.WRITE_BLOCKING)
                    if (n <= 0) break
                    offset += n
                }
                // Chỉ đếm phần loa nhận thật; write lỗi mà vẫn cộng thì vòng chờ dưới không bao giờ xong.
                framesWritten += offset / 2
            }
            // Chờ loa phát hết phần đã ghi rồi mới báo xong (không cắt cụt câu cuối).
            // Đầu đọc đứng yên quá STALL_MS (loa bị chiếm, lỗi phần cứng) → thoát, không treo.
            if (started) {
                var lastHead = -1L
                var stalledMs = 0L
                while (!Thread.currentThread().isInterrupted) {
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
            // AudioTrack đã bị nhả.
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
        // pause()+flush() trước: write(WRITE_BLOCKING) không nhận interrupt, chỉ nhả khi loa dừng.
        oldTrack?.let {
            try {
                it.pause()
                it.flush()
            } catch (_: IllegalStateException) {
            }
        }
        // Đợi luồng ghi thoát hẳn rồi mới nhả AudioTrack (tránh write() trên track đã release).
        try {
            oldWriter?.join(JOIN_MS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        oldTrack?.release()
    }

    companion object {
        private val END = ByteArray(0)
        private const val MAX_QUEUED_CHUNKS = 512
        private const val STALL_MS = 1500L
        private const val JOIN_MS = 300L
        private const val POLL_MS = 50L
    }
}
