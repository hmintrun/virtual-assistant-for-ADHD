package com.proplan.proplan_va

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * The alarm service and Flutter share one player, even when Android recreates
 * the Activity. All MediaPlayer operations run on the same looper.
 */
object SessionEndChimePlayer {
    const val ASSET = "assets/audio/melbel_session_end.ogg"
    private val main = Handler(Looper.getMainLooper())
    private val audio by lazy {
        Handler(HandlerThread("SessionChime").apply { start() }.looper)
    }
    private var standby: MediaPlayer? = null
    private var keepUntilMs = 0L
    private val expireStandby = Runnable {
        standby?.release()
        standby = null
    }
    private var active: MediaPlayer? = null
    private var playingId: String? = null
    private val waiters = mutableListOf<(Boolean) -> Unit>()
    // Remember interrupted runs too: an alarm arriving just after a mic tap
    // must not start the sound again. Keep unrelated runs independent.
    private val recent = mutableMapOf<String, Pair<Long, Boolean>>()

    private fun prepare(context: Context): MediaPlayer {
        val mp = MediaPlayer()
        try {
            mp.setWakeMode(context, PowerManager.PARTIAL_WAKE_LOCK)
            mp.setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ALARM)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build())
            // The alarm service may precede Flutter engine startup.
            context.assets.openFd("flutter_assets/$ASSET").use {
                mp.setDataSource(it.fileDescriptor, it.startOffset, it.length)
            }
            mp.prepare()
            return mp
        } catch (error: Exception) {
            mp.release()
            throw error
        }
    }

    fun prewarm(context: Context, keepMs: Long = 60_000L) {
        audio.post {
            audio.removeCallbacks(expireStandby)
            if (standby == null && active == null) {
                standby = runCatching { prepare(context) }.getOrNull()
            }
            val now = SystemClock.elapsedRealtime()
            keepUntilMs = maxOf(keepUntilMs, now + keepMs)
            audio.postDelayed(expireStandby, keepUntilMs - now)
        }
    }

    private fun finish(mp: MediaPlayer, completed: Boolean) {
        if (mp !== active) return
        active = null
        playingId?.let { recent[it] = SystemClock.elapsedRealtime() to completed }
        playingId = null
        runCatching { mp.release() }
        val replies = waiters.toList()
        waiters.clear()
        main.post { replies.forEach { it(completed) } }
    }

    fun ring(context: Context, id: String, claim: () -> Boolean = { true },
             onStarted: ((Boolean) -> Unit)? = null,
             onDone: (Boolean) -> Unit) {
        audio.post {
            val now = SystemClock.elapsedRealtime()
            recent.entries.removeAll { now - it.value.first > 15_000L }
            if (id == playingId) {
                claim()
                waiters.add(onDone)
                main.post { onStarted?.invoke(true) }
                return@post
            }
            val previous = recent[id]
            if (previous != null) {
                claim()
                main.post {
                    // Already played or deliberately silenced, no system beep.
                    onStarted?.invoke(true)
                    onDone(previous.second)
                }
                return@post
            }
            active?.let { finish(it, false) }
            try {
                val mp = standby ?: prepare(context)
                standby = null
                keepUntilMs = 0L
                if (!claim()) {
                    mp.release()
                    recent[id] = SystemClock.elapsedRealtime() to false
                    main.post { onDone(false) }
                    return@post
                }
                active = mp
                playingId = id
                waiters.add(onDone)
                mp.setOnCompletionListener {
                    finish(it, true)
                    prewarm(context)
                }
                mp.setOnErrorListener { failed, _, _ ->
                    finish(failed, false)
                    true
                }
                mp.start()
                main.post { onStarted?.invoke(true) }
                audio.postDelayed({ finish(mp, false) }, 4000L)
            } catch (_: Exception) {
                claim()
                main.post { onStarted?.invoke(false) }
                val mp = active
                if (mp != null) finish(mp, false) else main.post { onDone(false) }
            }
        }
    }

    private fun stop(id: String?, done: () -> Unit) {
        audio.post {
            if (id == null || id == playingId) active?.let { finish(it, false) }
            if (id != null) recent[id] = SystemClock.elapsedRealtime() to false
            main.post { done() }
        }
    }

    fun bind(context: Context, messenger: BinaryMessenger): MethodChannel {
        prewarm(context)
        return MethodChannel(messenger, "proplan/session_chime").apply {
            setMethodCallHandler { call, result ->
                val id = call.argument<String>("runId")?.takeIf { it.isNotBlank() }
                when (call.method) {
                    "ring" -> {
                        if (id == null || call.argument<String>("asset") != ASSET) {
                            result.success(false)
                        } else {
                            ring(context, id) { result.success(it) }
                        }
                    }
                    "stop" -> stop(id) { result.success(true) }
                    "scheduleEnd" -> {
                        val due = call.argument<Number>("endsAtMs")?.toLong()
                        val title = call.argument<String>("stepTitle").orEmpty()
                        result.success(id != null && due != null &&
                            SessionEndAlarm.schedule(context, id, due, title))
                    }
                    "cancelEnd" -> {
                        SessionEndAlarm.cancel(context)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }
}