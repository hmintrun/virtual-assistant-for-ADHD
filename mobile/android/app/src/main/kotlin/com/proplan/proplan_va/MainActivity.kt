package com.proplan.proplan_va

import android.Manifest
import android.app.ActivityManager
import android.app.AlarmManager
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        // flutter_local_notifications mở Activity bằng action này (chạm thông báo
        // hoặc full-screen intent) và gắn payload vào extra "payload".
        private const val SELECT_NOTIFICATION = "SELECT_NOTIFICATION"
        private const val PAYLOAD_EXTRA = "payload"
        // Khớp AlarmService.focusEndPayloadPrefix bên Dart.
        private const val FOCUS_END_PREFIX = "focus_end:"
        // Chuông mở app: tạm hiện trên màn khóa đủ cho 5 phút Check-in (+1 phút dư);
        // Dart (recoverOnAppStart / stop) sẽ đặt lại hạn chính xác ngay sau đó.
        private const val ALARM_LAUNCH_WINDOW_MS = 6 * 60 * 1000L
        private const val LOCK_TASK_PREFS = "proplan_focus_pin_prefs"
        private const val LOCK_TASK_EXPIRES_AT_KEY = "lock_task_expires_at_ms"
    }

    // Mốc (epoch ms) hết hạn cờ hiện-trên-màn-khóa; 0 = không có cờ.
    // Báo thức nền (isolate riêng) trả DND được nhưng không chạm được Activity →
    // tự kiểm tra hạn mỗi lần Activity hiện lại để không dính màn khóa sau phiên.
    private var lockScreenExpiresAtMs = 0L

    override fun onStart() {
        super.onStart()
        if (lockScreenExpiresAtMs in 1..System.currentTimeMillis()) {
            setLockScreenFlags(visible = false, turnScreenOn = false)
        }
        checkExpiredLockTask()
    }

    override fun onResume() {
        super.onResume()
        checkExpiredLockTask()
    }

    private fun checkExpiredLockTask() {
        val expiresAt = getSharedPreferences(LOCK_TASK_PREFS, MODE_PRIVATE)
            .getLong(LOCK_TASK_EXPIRES_AT_KEY, 0L)
        if (expiresAt in 1..System.currentTimeMillis()) {
            stopFocusLockTask()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Bật cờ TRƯỚC super.onCreate để khung hình đầu tiên đã hiện trên màn khóa.
        // savedInstanceState != null: Activity tạo lại (xoay/đổi theme) với intent cũ → bỏ qua.
        if (savedInstanceState == null) applyAlarmLaunchFlags(intent)
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        applyAlarmLaunchFlags(intent)
        super.onNewIntent(intent)
    }

    /// Chuông hết phiên (UF3 → UF5) mở app: hiện trên màn khóa + bật sáng màn hình
    /// để người dùng thấy ngay Check-in. Không gỡ màn khóa (không requestDismissKeyguard):
    /// muốn sang app khác vẫn phải mở khóa như bình thường. Dart tắt cờ khi kết thúc phiên.
    private fun applyAlarmLaunchFlags(intent: Intent?) {
        if (intent?.action != SELECT_NOTIFICATION) return
        // Mở lại từ "Ứng dụng gần đây" → Android gửi lại intent thông báo cũ; không phải chuông mới.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        val payload = intent.getStringExtra(PAYLOAD_EXTRA) ?: return
        if (payload.startsWith(FOCUS_END_PREFIX)) {
            setLockScreenFlags(
                visible = true,
                turnScreenOn = true,
                expiresAtMs = System.currentTimeMillis() + ALARM_LAUNCH_WINDOW_MS,
            )
        }
    }

    private fun setLockScreenFlags(visible: Boolean, turnScreenOn: Boolean, expiresAtMs: Long = 0L) {
        lockScreenExpiresAtMs = if (visible) expiresAtMs else 0L
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(visible)
            setTurnScreenOn(turnScreenOn)
        } else {
            @Suppress("DEPRECATION")
            val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED
            @Suppress("DEPRECATION")
            val screenOn = WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            if (visible) window.addFlags(flags) else window.clearFlags(flags)
            if (turnScreenOn) window.addFlags(screenOn) else window.clearFlags(screenOn)
        }
    }

    private fun isLockTaskActive(): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val state = getSystemService(ActivityManager::class.java)?.lockTaskModeState
                    ?: ActivityManager.LOCK_TASK_MODE_NONE
                state != ActivityManager.LOCK_TASK_MODE_NONE
            } else {
                false
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun startFocusLockTask(expiresAtMs: Long = 0L): Boolean {
        return try {
            val prefs = getSharedPreferences(LOCK_TASK_PREFS, MODE_PRIVATE).edit()
            if (expiresAtMs > 0L) {
                prefs.putLong(LOCK_TASK_EXPIRES_AT_KEY, expiresAtMs)
            } else {
                prefs.remove(LOCK_TASK_EXPIRES_AT_KEY)
            }
            prefs.apply()
            if (!isLockTaskActive()) {
                startLockTask()
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun stopFocusLockTask(): Boolean {
        return try {
            getSharedPreferences(LOCK_TASK_PREFS, MODE_PRIVATE)
                .edit()
                .remove(LOCK_TASK_EXPIRES_AT_KEY)
                .apply()
            if (isLockTaskActive()) {
                stopLockTask()
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    // Phát giọng Gemini TTS dạng stream (thay plugin flutter_pcm_sound bị rè).
    private var pcmPlayer: PcmStreamPlayer? = null
    private var sessionChime: SessionEndChimePlayer? = null

    override fun onDestroy() {
        pcmPlayer?.release()
        pcmPlayer = null
        sessionChime?.dispose()
        sessionChime = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pcmPlayer?.release() // Engine gắn lại: nhả loa cũ trước khi tạo mới.
        pcmPlayer = PcmStreamPlayer(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        sessionChime?.dispose()
        sessionChime = SessionEndChimePlayer(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "proplan/device_state")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "readPermissions" -> result.success(readPermissions())
                    // Tách riêng khỏi readPermissions: backend /devices/{id}/state cấm field lạ.
                    // Android < 14 tự cấp full-screen intent khi đã khai báo trong manifest.
                    "canUseFullScreenIntent" -> result.success(
                        Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE ||
                            getSystemService(NotificationManager::class.java)?.canUseFullScreenIntent() == true
                    )
                    "setLockScreenVisible" -> {
                        val visible = call.argument<Boolean>("visible") ?: false
                        val turnScreenOn = call.argument<Boolean>("turnScreenOn") ?: false
                        val expiresAtMs = call.argument<Number>("expiresAtMs")?.toLong() ?: 0L
                        setLockScreenFlags(visible, turnScreenOn && visible, expiresAtMs)
                        result.success(true)
                    }
                    "startFocusLockTask" -> {
                        val expiresAtMs = call.argument<Number>("expiresAtMs")?.toLong() ?: 0L
                        result.success(startFocusLockTask(expiresAtMs))
                    }
                    "stopFocusLockTask" -> result.success(stopFocusLockTask())
                    "isFocusLockTaskActive" -> result.success(isLockTaskActive())
                    else -> result.notImplemented()
                }
            }
    }

    private fun readPermissions(): Map<String, String> {
        val notifications = getSystemService(NotificationManager::class.java)
        val alarms = getSystemService(AlarmManager::class.java)
        fun permission(allowed: Boolean?) = when (allowed) {
            true -> "granted"
            false -> "denied"
            null -> "unknown"
        }
        return mapOf(
            "notification_permission" to permission(notifications?.areNotificationsEnabled()),
            "microphone_permission" to permission(
                checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
            ),
            "dnd_permission" to permission(notifications?.isNotificationPolicyAccessGranted),
            "alarm_capability" to when {
                alarms == null -> "unknown"
                Build.VERSION.SDK_INT < Build.VERSION_CODES.S || alarms.canScheduleExactAlarms() -> "exact_granted"
                else -> "inexact_only"
            }
        )
    }
}
