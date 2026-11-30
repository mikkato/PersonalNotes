package ru.mytolm.personalnotes

import android.app.ActivityManager
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.BatteryManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.plugin.common.MethodChannel

// WorkManager plugin (be.tramckrijte.workmanager) registers automatically via
// Flutter's GeneratedPluginRegistrant; the Dart callback dispatcher is wired
// in main.dart via Workmanager().initialize(...) (design §4e).
// local_auth's BiometricPrompt requires a FragmentActivity host (biometric
// unlock opt-in), hence FlutterFragmentActivity instead of FlutterActivity.
//
// v1.4.1 «как Bitwarden»: различаем «смартфон блокировали и разблокировали»
// (при возврате пускаем сразу — системный кред уже доказан) от «приложение
// просто сворачивали» (показываем гейт палец/PIN).
//
// Эталонный детектор (engineering brief; сверено с AOSP/Bitwarden/1Password):
//  • KeyguardManager.addKeyguardLockedStateListener (API 33+) —
//    авторитетный детектор фронта «keyguard закрылся»: SCREEN_OFF при
//    face-unlock НЕ приходит (экран не гаснет), а одиночный
//    isKeyguardLocked() в onPause гоночит (при нажатии питания keyguard
//    включается ПОСЛЕ onPause).
//  • ACTION_SCREEN_OFF — фолбэк до API 30 и страховка сверху.
//  • ACTION_USER_PRESENT — только при isDeviceSecure (на устройствах без
//    кред-локскрина приходит просто от пробуждения — issuetracker 328028604).
// Флаг — consume-once latch: Dart дёргает consumeUnlock на resumed только
// когда MK уже сброшен на паузе, так что ложного «пускаем» не выходит.
class MainActivity : FlutterFragmentActivity() {

    @Volatile private var deviceWasLocked = false

    private val lockReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_OFF -> deviceWasLocked = true
                Intent.ACTION_USER_PRESENT -> {
                    // без кред-локскрина USER_PRESENT = просто пробуждение,
                    // «доказательства» разблокировки нет — не считаем
                    val km = context?.getSystemService(Context.KEYGUARD_SERVICE)
                            as? KeyguardManager
                    if (km?.isDeviceSecure == true) deviceWasLocked = true
                }
            }
        }
    }

    private var keyguardManager: KeyguardManager? = null

    private val keyguardListener =
        KeyguardManager.KeyguardLockedStateListener { locked ->
            if (locked) deviceWasLocked = true
        }

    override fun configureFlutterEngine(
        flutterEngine: io.flutter.embedding.engine.FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pn/device")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "consumeUnlock" -> {
                        // tie-breaker: keyguard всё ещё закрыт — это не
                        // «разблокировали», а «ещё не открыли»
                        val stillLocked =
                            keyguardManager?.isKeyguardLocked == true
                        val v = deviceWasLocked && !stillLocked
                        deviceWasLocked = false
                        result.success(v)
                    }
                    "deviceInfo" -> {
                        // «О программе»: железо/память/диск — из системы
                        val am = getSystemService(Context.ACTIVITY_SERVICE)
                                as ActivityManager
                        val mi = ActivityManager.MemoryInfo()
                        am.getMemoryInfo(mi)
                        val dm = android.os.StatFs(
                            dataDir.absolutePath)
                        val pi = packageManager
                            .getPackageInfo(packageName, 0)
                        result.success(mapOf(
                            "model" to "${Build.MANUFACTURER} ${Build.MODEL}",
                            "android" to Build.VERSION.RELEASE,
                            "sdk" to Build.VERSION.SDK_INT,
                            "ramTotal" to mi.totalBytes,
                            "ramAvail" to mi.availMem,
                            "diskTotal" to dm.totalBytes,
                            "diskFree" to dm.availableBytes,
                            "appVersion" to (pi.longVersionCode
                                .let { pi.versionName }),
                            "appBuild" to (
                                if (android.os.Build.VERSION.SDK_INT >= 28)
                                    pi.longVersionCode
                                else pi.versionCode.toLong()),
                            "battery" to run {
                                val bi = IntentFilter(
                                    Intent.ACTION_BATTERY_CHANGED)
                                    .let { registerReceiver(null, it) }
                                val lvl = bi?.getIntExtra(
                                    BatteryManager.EXTRA_LEVEL, -1) ?: -1
                                val scale = bi?.getIntExtra(
                                    BatteryManager.EXTRA_SCALE, -1) ?: -1
                                if (lvl >= 0 && scale > 0)
                                    lvl * 100 / scale else -1
                            },
                        ))
                    }
                    "openUrl" -> {
                        try {
                            startActivity(Intent(Intent.ACTION_VIEW,
                                Uri.parse(call.argument<String>("url"))))
                            result.success(true)
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Регистрируем на всё время жизни процесса: после гашения экрана
        // активность уходит в onStop, и регистрация только до onStop теряла
        // USER_PRESENT при разблокировке (ключевой сигнал v1.4).
        val f = IntentFilter(Intent.ACTION_USER_PRESENT)
        f.addAction(Intent.ACTION_SCREEN_OFF)
        try {
            if (android.os.Build.VERSION.SDK_INT >= 33) {
                registerReceiver(lockReceiver, f, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(lockReceiver, f)
            }
        } catch (_: Exception) {}

        // авторитетный детектор «keyguard закрылся» (face-unlock экран не
        // гасит — SCREEN_OFF не приходит; слушатель ловит и этот случай)
        val km = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        keyguardManager = km
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            try {
                km.addKeyguardLockedStateListener(
                    mainExecutor, keyguardListener)
            } catch (_: Exception) {}
        }

        // превью в недавних: API 33+ — системный переключатель снимка
        // recents, живые скриншоты остаются разрешены
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            try { setRecentsScreenshotEnabled(false) } catch (_: Exception) {}
        }
    }

    override fun onDestroy() {
        try { unregisterReceiver(lockReceiver) } catch (_: Exception) {}
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            try {
                keyguardManager?.removeKeyguardLockedStateListener(
                    keyguardListener)
            } catch (_: Exception) {}
        }
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        // фолбэк до API 33: закрытое превью в переключателе приложений по
        // фокусу окна — надёжнее pause/resume (срабатывает ДО снятия
        // thumbnail и при возврате тапом по карточке recents)
        if (android.os.Build.VERSION.SDK_INT < 33) {
            if (hasFocus) {
                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            } else {
                window.setFlags(
                    WindowManager.LayoutParams.FLAG_SECURE,
                    WindowManager.LayoutParams.FLAG_SECURE)
            }
        }
    }
}
