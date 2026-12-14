package com.proplan.proplan_va

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.NotificationCompat

/** One local deadline for the active focus run. No network, UI or Flutter
 * startup is required to start the sound. Check-in still owns the outcome. */
class SessionEndAlarm : Service() {
    companion object {
        private const val CHANNEL = "focus_session_end"
        private const val VISUAL_CHANNEL = "focus_end_check_in"
        private const val NOTIFICATION_ID = 9001
        private const val PREFS = "session_end_alarm"
        private const val RUN = "run"
        private const val DUE = "due"
        private const val TITLE = "title"
        private const val FLAGS = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT

        private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        private var preparedNotification: Pair<String, Notification>? = null

        private fun operation(context: Context, id: String, due: Long): PendingIntent {
            val intent = Intent(context, SessionEndAlarm::class.java)
                .putExtra(RUN, id).putExtra(DUE, due)
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                PendingIntent.getForegroundService(context, NOTIFICATION_ID, intent, FLAGS)
            } else {
                PendingIntent.getService(context, NOTIFICATION_ID, intent, FLAGS)
            }
        }

        fun restore(context: Context) {
            val store = prefs(context)
            val id = store.getString(RUN, null) ?: return
            val due = store.getLong(DUE, 0)
            if (due > System.currentTimeMillis()) {
                schedule(context, id, due, store.getString(TITLE, "").orEmpty())
            } else {
                cancel(context)
            }
        }

        fun schedule(context: Context, id: String, due: Long, title: String): Boolean {
            if (due <= System.currentTimeMillis()) return false
            val alarms = context.getSystemService(AlarmManager::class.java) ?: return false
            return try {
                // Prepare both channel and PendingIntent outside the critical
                // path. On a cold start the service reconstructs them.
                preparedNotification = id to notification(context, id, due, title, true)
                val open = PendingIntent.getActivity(context, NOTIFICATION_ID,
                    Intent(context, MainActivity::class.java).setAction(Intent.ACTION_MAIN), FLAGS)
                alarms.setAlarmClock(AlarmManager.AlarmClockInfo(due, open), operation(context, id, due))
                prefs(context).edit().putString(RUN, id).putLong(DUE, due)
                    .putString(TITLE, title).apply()
                SessionEndChimePlayer.prewarm(context, due - System.currentTimeMillis() + 60_000L)
                true
            } catch (_: Exception) {
                cancel(context)
                false
            }
        }

        fun cancel(context: Context) {
            preparedNotification = null
            prefs(context).edit().clear().apply()
            runCatching {
                val alarm = operation(context, "", 0)
                context.getSystemService(AlarmManager::class.java)?.cancel(alarm)
                alarm.cancel()
            }
            runCatching { context.getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID) }
        }

        fun validLaunch(context: Context, id: String, intent: Intent): Boolean {
            val store = prefs(context)
            val due = store.getLong(DUE, 0)
            return id.isNotBlank() && id == store.getString(RUN, null) &&
                due == intent.getLongExtra(DUE, -1) &&
                System.currentTimeMillis() - due in 0..300_000L
        }

        private fun notification(app: Context, id: String, due: Long, title: String, ownAudio: Boolean): Notification {
            // A SILENT notification suppresses the lock-screen intent on some
            // devices. Keep the alert and vibration, but use only one sound.
            val channelId = if (ownAudio) VISUAL_CHANNEL else CHANNEL
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(channelId,
                    if (ownAudio) "Xác nhận kết quả phiên" else "Chuông kết thúc phiên",
                    NotificationManager.IMPORTANCE_HIGH)
                channel.setSound(if (ownAudio) null else RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM),
                    AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM).build())
                channel.enableVibration(true)
                app.getSystemService(NotificationManager::class.java)?.createNotificationChannel(channel)
            }
            // Same action and extras as flutter_local_notifications, including
            // cold-start taps delivered by getNotificationAppLaunchDetails().
            val tap = PendingIntent.getActivity(app, NOTIFICATION_ID,
                Intent(app, MainActivity::class.java).setAction("SELECT_NOTIFICATION")
                    .putExtra("notificationId", NOTIFICATION_ID).putExtra("payload", "focus_end:$id")
                    .putExtra(DUE, due), FLAGS)
            val builder = NotificationCompat.Builder(app, channelId)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle("Hết phiên tập trung")
                .setContentText("Bạn làm \"$title\" tới đâu rồi?")
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setCategory(Notification.CATEGORY_ALARM)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setAutoCancel(true).setContentIntent(tap).setFullScreenIntent(tap, true)
                .setWhen(due).setTimeoutAfter(300_000L)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            if (ownAudio) builder.setVibrate(longArrayOf(0L, 180L)).setOnlyAlertOnce(true)
            else builder.setSound(RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM))
            return builder.build()
        }
    }

    override fun onBind(intent: Intent?) = null

    private var latestStart = 0

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        latestStart = startId
        val app = applicationContext
        val store = prefs(app)
        val id = store.getString(RUN, null)
        val due = store.getLong(DUE, 0)
        if (id == null || intent == null || id != intent.getStringExtra(RUN) ||
            due != intent.getLongExtra(DUE, -1) || System.currentTimeMillis() - due !in 0..300_000L) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        val title = store.getString(TITLE, "").orEmpty()
        val manager = getSystemService(NotificationManager::class.java)
        var finished = false
        fun finish(fallback: Boolean) {
            if (finished || startId != latestStart) return
            finished = true
            val current = id == store.getString(RUN, null) && due == store.getLong(DUE, 0)
            // Keep the check-in notification after playback, unless Flutter
            // has already opened check-in or cancelled the session.
            stopForeground(if (current && !fallback) STOP_FOREGROUND_DETACH else STOP_FOREGROUND_REMOVE)
            if (current && fallback) {
                runCatching { manager?.notify(NOTIFICATION_ID, notification(app, id, due, title, false)) }
            }
            stopSelf(startId)
        }

        try {
            val notice = preparedNotification?.takeIf { it.first == id }?.second
                ?: notification(app, id, due, title, true)
            preparedNotification = null
            // Android 17 silences background playback without a media FGS.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notice, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
            } else {
                startForeground(NOTIFICATION_ID, notice)
            }
        } catch (_: Exception) {
            finish(true)
            return START_NOT_STICKY
        }

        val muted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = manager?.getNotificationChannel(CHANNEL)
            val alerts = manager?.getNotificationChannel(VISUAL_CHANNEL)
            alerts?.importance == NotificationManager.IMPORTANCE_NONE ||
                (channel != null && (channel.importance == NotificationManager.IMPORTANCE_NONE || channel.sound == null))
        } else false
        if (muted || System.currentTimeMillis() - due > 15_000L) {
            finish(false)
            return START_NOT_STICKY
        }

        // Only one path may start audio. If the decoder is stalled, let
        // Android handle the alarm sound and discard the late native start.
        val claimed = java.util.concurrent.atomic.AtomicBoolean()
        val handler = Handler(Looper.getMainLooper())
        handler.postDelayed({
            if (claimed.compareAndSet(false, true)) finish(true)
        }, 800L)
        handler.postDelayed({ finish(false) }, 5500L)
        SessionEndChimePlayer.ring(app, id,
            claim = { claimed.compareAndSet(false, true) },
            onStarted = { if (!it) finish(true) },
            onDone = { finish(false) })
        return START_NOT_STICKY
    }
}

/** Re-arm the deadline on reboot without starting media playback at boot. */
class SessionEndBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON" -> SessionEndAlarm.restore(context.applicationContext)
        }
    }
}