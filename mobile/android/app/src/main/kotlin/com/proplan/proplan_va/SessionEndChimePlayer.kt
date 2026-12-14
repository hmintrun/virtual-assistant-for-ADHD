package com.proplan.proplan_va

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import io.flutter.FlutterInjector
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Chuông hết phiên khi app đang mở (#203).
 *
 * Phát bằng MediaPlayer với USAGE_ALARM, đặt thuộc tính trước khi nạp file,
 * vì chế độ Không làm phiền của phiên chỉ cho kênh báo thức kêu. Trả kết quả
 * cho Dart khi chuông kêu xong để Melbel hỏi check-in sau tiếng chuông.
 */
class SessionEndChimePlayer(private val context: Context, messenger: BinaryMessenger) {
    private var player: MediaPlayer? = null
    private val channel = MethodChannel(messenger, "proplan/session_chime")

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ring" -> ring(call.argument<String>("asset"), result)
                "stop" -> {
                    stop()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun ring(asset: String?, result: MethodChannel.Result) {
        if (asset.isNullOrBlank()) {
            result.success(false)
            return
        }
        stop()
        var answered = false
        fun answer(ok: Boolean) {
            if (answered) return
            answered = true
            result.success(ok)
        }
        try {
            val key = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset(asset)
            val fd = context.assets.openFd(key)
            val mp = MediaPlayer()
            player = mp
            mp.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
            )
            fd.use { mp.setDataSource(it.fileDescriptor, it.startOffset, it.length) }
            mp.setOnCompletionListener {
                release(it)
                answer(true)
            }
            mp.setOnErrorListener { failed, _, _ ->
                release(failed)
                answer(false)
                true
            }
            mp.prepare()
            mp.start()
        } catch (_: Exception) {
            player?.let { release(it) }
            answer(false)
        }
    }

    private fun release(mp: MediaPlayer) {
        if (player === mp) player = null
        try {
            mp.release()
        } catch (_: Exception) {
        }
    }

    fun stop() {
        val mp = player ?: return
        player = null
        try {
            if (mp.isPlaying) mp.stop()
        } catch (_: Exception) {
        }
        try {
            mp.release()
        } catch (_: Exception) {
        }
    }

    fun dispose() {
        stop()
        channel.setMethodCallHandler(null)
    }
}
