package ru.mytolm.personalnotes

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.plugin.common.MethodChannel

// WorkManager plugin (be.tramckrijte.workmanager) registers automatically via
// Flutter's GeneratedPluginRegistrant; the Dart callback dispatcher is wired
// in main.dart via Workmanager().initialize(...) (design §4e).
// local_auth's BiometricPrompt requires a FragmentActivity host (biometric
// unlock opt-in), hence FlutterFragmentActivity instead of FlutterActivity.
//
// v1.4 «как Bitwarden»: различаем «смартфон блокировали и разблокировали»
// (ACTION_USER_PRESENT — человек уже доказал право на устройство системным
// паролем/пальцем → приложение пускаем сразу) от «приложение свернули»
// (USER_PRESENT не было → просим палец/PIN). Флаг ставится только пока
// активность на паузе; Flutter забирает его один раз (consumeUnlock).
class MainActivity : FlutterFragmentActivity() {

    @Volatile private var paused = false
    @Volatile private var unlockedWhilePaused = false

    private val lockReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                // успешная разблокировка keyguard'а системным кредом
                Intent.ACTION_USER_PRESENT -> unlockedWhilePaused = true
                // экран гас при блокировке устройства (face-unlock может не
                // погасить экран и не всегда даёт USER_PRESENT — это второй
                // сигнал «устройство блокировали»); возврат к нам после
                // SCREEN_OFF возможен только разблокировав смартфон.
                // Флаг ставим без гейда paused: SCREEN_OFF приходит раньше
                // onPause, а consumeUnlock Dart дёргает только когда MK уже
                // сброшен на паузе — ложного «пускаем» не выходит.
                Intent.ACTION_SCREEN_OFF -> screenOffWhilePaused = true
            }
        }
    }

    @Volatile private var screenOffWhilePaused = false

    override fun configureFlutterEngine(
        flutterEngine: io.flutter.embedding.engine.FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pn/device")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "consumeUnlock" -> {
                        val v = unlockedWhilePaused || screenOffWhilePaused
                        unlockedWhilePaused = false
                        screenOffWhilePaused = false
                        result.success(v)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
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
    }

    override fun onDestroy() {
        try { unregisterReceiver(lockReceiver) } catch (_: Exception) {}
        super.onDestroy()
    }

    override fun onPause() {
        // только что свёрнуто — с этого момента ждём USER_PRESENT
        paused = true
        // закрытый превью в переключателе приложений: в списке недавних не
        // видно содержимого (ни заголовков, ни текста заметок).
        window.setFlags(
            WindowManager.LayoutParams.FLAG_SECURE,
            WindowManager.LayoutParams.FLAG_SECURE)
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        paused = false
    }
}
