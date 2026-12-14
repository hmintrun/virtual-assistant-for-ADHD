package com.proplan.proplan_va

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.FlutterInjector
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * Chuông hết phiên khi app đang mở hoặc vừa được đánh thức từ màn khóa (#203).
 *
 * Pre-prepare sẵn một MediaPlayer dùng USAGE_ALARM trên luồng nền để lần phát
 * đầu (fg0) cũng bắt đầu < 20 ms và không cạnh tranh tiếng thông báo hệ thống.
 */
class SessionEndChimePlayer(private val context: Context, messenger: BinaryMessenger) {
    companion object {
        const val DEFAULT_ASSET = "assets/audio/melbel_session_end.ogg"
        private const val ALARM_DEDUP_WINDOW_MS = 15_000L
    }

    private val channel = MethodChannel(messenger, "proplan/session_chime")
    private val mainHandler = Handler(Looper.getMainLooper())
    private val prepareExecutor = Executors.newSingleThreadExecutor()
    private val standbyLock = Any()

    @Volatile
    private var disposed = false

    private var standbyPlayer: MediaPlayer? = null
    private var standbyAsset: String? = null

    private var player: MediaPlayer? = null
    private var pendingDartResult: MethodChannel.Result? = null
    private var alarmChimeStartedAtMs = 0L
    private var alarmChimePlaying = false
    private var alarmChimeCompleted = false
    private var alarmChimeRunId: String? = null
    private var currentPlayToken = 0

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
        prewarm(DEFAULT_ASSET)
    }

    private fun createPreparedPlayer(asset: String): MediaPlayer {
        val key = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset(asset)
        val mp = MediaPlayer()
        try {
            mp.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
            )
            context.assets.openFd(key).use { fd ->
                mp.setDataSource(fd.fileDescriptor, fd.startOffset, fd.length)
            }
            mp.prepare()
            return mp
        } catch (e: Exception) {
            safeRelease(mp)
            throw e
        }
    }

    fun prewarm(asset: String = DEFAULT_ASSET) {
        if (disposed || asset.isBlank()) return
        synchronized(standbyLock) {
            if (standbyPlayer != null && standbyAsset == asset) return
        }
        try {
            prepareExecutor.execute {
                if (disposed) return@execute
                synchronized(standbyLock) {
                    if (disposed || (standbyPlayer != null && standbyAsset == asset)) return@execute
                }
                val prepared = try {
                    createPreparedPlayer(asset)
                } catch (_: Exception) {
                    return@execute
                }
                var discard = false
                synchronized(standbyLock) {
                    if (disposed || standbyPlayer != null) {
                        discard = true
                    } else {
                        standbyPlayer = prepared
                        standbyAsset = asset
                    }
                }
                if (discard) safeRelease(prepared)
            }
        } catch (_: Exception) {
        }
    }

    private fun takeStandbyOrPrepare(asset: String): MediaPlayer {
        var prepared: MediaPlayer? = null
        synchronized(standbyLock) {
            if (standbyPlayer != null && standbyAsset == asset) {
                prepared = standbyPlayer
                standbyPlayer = null
                standbyAsset = null
            } else if (standbyPlayer != null) {
                val old = standbyPlayer
                standbyPlayer = null
                standbyAsset = null
                safeRelease(old)
            }
        }
        return prepared ?: createPreparedPlayer(asset)
    }

    /**
     * Gọi ngay khi `focus_end:<runId>` mở/đánh thức Activity từ màn khóa để
     * chuông báo thức phát ngay (< 1s) mà không đợi thông báo SystemUI.
     */
    fun ringFromAlarmLaunch(runId: String?, asset: String = DEFAULT_ASSET): Boolean {
        val elapsed = SystemClock.elapsedRealtime() - alarmChimeStartedAtMs
        if (!runId.isNullOrBlank() &&
            runId == alarmChimeRunId &&
            elapsed in 0..ALARM_DEDUP_WINDOW_MS
        ) {
            return true
        }
        stopInternal(prewarmNext = false)
        val token = ++currentPlayToken
        alarmChimeRunId = runId
        alarmChimeStartedAtMs = SystemClock.elapsedRealtime()
        alarmChimePlaying = true
        alarmChimeCompleted = false
        return try {
            val mp = takeStandbyOrPrepare(asset)
            player = mp
            mp.setOnCompletionListener { finished ->
                mainHandler.post {
                    if (token != currentPlayToken) {
                        safeRelease(finished)
                        return@post
                    }
                    releaseActive(finished)
                    alarmChimePlaying = false
                    alarmChimeCompleted = true
                    completePendingDartResult(true)
                    prewarm(asset)
                }
            }
            mp.setOnErrorListener { failed, _, _ ->
                mainHandler.post {
                    if (token != currentPlayToken) {
                        safeRelease(failed)
                        return@post
                    }
                    releaseActive(failed)
                    alarmChimePlaying = false
                    alarmChimeCompleted = false
                    completePendingDartResult(false)
                    prewarm(asset)
                }
                true
            }
            mp.start()
            true
        } catch (_: Exception) {
            player?.let { releaseActive(it) }
            alarmChimePlaying = false
            alarmChimeCompleted = false
            prewarm(asset)
            false
        }
    }

    private fun ring(asset: String?, result: MethodChannel.Result) {
        if (asset.isNullOrBlank()) {
            result.success(false)
            return
        }
        val elapsed = SystemClock.elapsedRealtime() - alarmChimeStartedAtMs
        if (alarmChimePlaying && elapsed in 0..ALARM_DEDUP_WINDOW_MS) {
            completePendingDartResult(false)
            pendingDartResult = result
            return
        }
        if (alarmChimeCompleted && elapsed in 0..ALARM_DEDUP_WINDOW_MS) {
            alarmChimeCompleted = false
            result.success(true)
            return
        }

        stopInternal(prewarmNext = false)
        val token = ++currentPlayToken
        pendingDartResult = result
        try {
            val mp = takeStandbyOrPrepare(asset)
            player = mp
            mp.setOnCompletionListener { finished ->
                mainHandler.post {
                    if (token != currentPlayToken) {
                        safeRelease(finished)
                        return@post
                    }
                    releaseActive(finished)
                    completePendingDartResult(true)
                    prewarm(asset)
                }
            }
            mp.setOnErrorListener { failed, _, _ ->
                mainHandler.post {
                    if (token != currentPlayToken) {
                        safeRelease(failed)
                        return@post
                    }
                    releaseActive(failed)
                    completePendingDartResult(false)
                    prewarm(asset)
                }
                true
            }
            mp.start()
        } catch (_: Exception) {
            player?.let { releaseActive(it) }
            completePendingDartResult(false)
            prewarm(asset)
        }
    }

    private fun completePendingDartResult(ok: Boolean) {
        val pending = pendingDartResult ?: return
        pendingDartResult = null
        try {
            pending.success(ok)
        } catch (_: Exception) {
        }
    }

    private fun releaseActive(mp: MediaPlayer) {
        if (player === mp) player = null
        safeRelease(mp)
    }

    private fun safeRelease(mp: MediaPlayer?) {
        if (mp == null) return
        try {
            mp.release()
        } catch (_: Exception) {
        }
    }

    private fun stopInternal(prewarmNext: Boolean) {
        currentPlayToken++
        alarmChimePlaying = false
        alarmChimeCompleted = false
        completePendingDartResult(false)
        val mp = player ?: run {
            if (prewarmNext) prewarm(DEFAULT_ASSET)
            return
        }
        player = null
        try {
            if (mp.isPlaying) mp.stop()
        } catch (_: Exception) {
        }
        safeRelease(mp)
        if (prewarmNext) prewarm(DEFAULT_ASSET)
    }

    fun stop() {
        stopInternal(prewarmNext = true)
    }

    fun dispose() {
        disposed = true
        stopInternal(prewarmNext = false)
        var leftover: MediaPlayer?
        synchronized(standbyLock) {
            leftover = standbyPlayer
            standbyPlayer = null
            standbyAsset = null
        }
        safeRelease(leftover)
        try {
            prepareExecutor.shutdownNow()
        } catch (_: Exception) {
        }
        channel.setMethodCallHandler(null)
    }
}
