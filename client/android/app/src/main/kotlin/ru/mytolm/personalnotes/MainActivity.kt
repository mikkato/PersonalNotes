package ru.mytolm.personalnotes

import android.app.ActivityManager
import android.app.KeyguardManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.BatteryManager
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

    // ---- v1.8.0 «Хранить локально» ----
    private companion object { const val REQ_PICK_FOLDER = 41; const val REQ_MIC = 42 }
    private var pendingFolderResult: MethodChannel.Result? = null

    // ---- v1.9.7: диктовка ----
    private var speech: ru.mytolm.personalnotes.speech.SpeechEngine? = null
    private var speechChannel: MethodChannel? = null
    private var pendingMicResult: MethodChannel.Result? = null

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>,
        grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_MIC) {
            val res = pendingMicResult
            pendingMicResult = null
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
            res?.success(granted)
        }
    }

    /// Человекочитаемое имя папки + живой ли persistable-грант.
    private fun folderInfo(uri: String?): Map<String, Any?> {
        if (uri.isNullOrEmpty()) return mapOf("ok" to false)
        val granted = contentResolver.persistedUriPermissions.any {
            it.uri.toString() == uri && it.isWritePermission
        }
        val name = try {
            // имя из tree-uri: …tree/primary%2FDocuments%2FNotes → «Documents/Notes»
            java.net.URLDecoder.decode(
                uri.substringAfterLast('/').replace("+", "%2B"), "UTF-8")
                .substringAfterLast(':')
        } catch (_: Exception) {
            uri.substringAfterLast('/')
        }
        return mapOf("ok" to true, "granted" to granted, "name" to name)
    }

    override fun onActivityResult(
        requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PICK_FOLDER) {
            val res = pendingFolderResult
            pendingFolderResult = null
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null) {
                res?.success(null)
                return
            }
            try {
                contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            } catch (e: Exception) {
                // грант не постоянный — писать после перезапуска нельзя;
                // молча сохранить такой URI = обещать бэкап, который не выйдет
                res?.error("not_persistable",
                    "Система не дала постоянное право на эту папку: "
                        + (e.message ?: ""), null)
                return
            }
            res?.success(uri.toString())
        }
    }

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

    // v1.9.16 (краш Huawei Android 12): ANY-поле, а не поле типа
    // KeyguardLockedStateListener (API 33). Lamba-класс реализует этот
    // интерфейс — его загрузка на API<33 падала с NoClassDefFoundError
    // прямо в <init> активности, ДО всяких проверок SDK_INT.
    private var keyguardListener: Any? = null

    override fun configureFlutterEngine(
        flutterEngine: io.flutter.embedding.engine.FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // ---- v1.9.7: диктовка (push-to-talk + локальный STT sherpa-onnx) ----
        speech = ru.mytolm.personalnotes.speech.SpeechEngine(
            filesRoot = filesDir,
            toDart = { method, args ->
                // события прогресса установки — на канал pn/speech
                speechChannel?.invokeMethod(method, args)
            },
        )
        speechChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "pn/speech")
        speechChannel!!
            .setMethodCallHandler { call, result ->
                val eng = speech
                when (call.method) {
                    "micPermission" -> {
                        val granted = checkSelfPermission(
                            android.Manifest.permission.RECORD_AUDIO
                        ) == android.content.pm.PackageManager.PERMISSION_GRANTED
                        if (granted) {
                            result.success(true)
                        } else {
                            pendingMicResult = result
                            requestPermissions(
                                arrayOf(android.Manifest.permission.RECORD_AUDIO),
                                REQ_MIC)
                        }
                    }
                    "models" -> result.success(eng?.modelStatus())
                    "installModel" -> {
                        eng?.install(call.argument<String>("id") ?: "")
                        result.success(true)
                    }
                    "cancelInstall" -> { eng?.cancelInstall(); result.success(true) }
                    "deleteModel" -> {
                        eng?.deleteModel(call.argument<String>("id") ?: "")
                        result.success(true)
                    }
                    "recordStart" -> {
                        if (checkSelfPermission(
                                android.Manifest.permission.RECORD_AUDIO
                            ) != android.content.pm.PackageManager.PERMISSION_GRANTED
                        ) {
                            result.error("no_permission",
                                "Нет разрешения на микрофон", null)
                            return@setMethodCallHandler
                        }
                        result.success(eng?.recordStart(cacheDir))
                    }
                    "recordStop" -> result.success(eng?.recordStop())
                    "recordCancel" -> { eng?.recordCancel(); result.success(true) }
                    "amplitude" -> result.success(eng?.amplitude() ?: 0f)
                    "transcribe" -> {
                        val path = call.argument<String>("path") ?: ""
                        val id = call.argument<String>("modelId") ?: ""
                        eng?.transcribe(path, id,
                            onSuccess = { text ->
                                runOnUiThread {
                                    try { result.success(mapOf("text" to text)) }
                                    catch (_: Exception) {}
                                }
                            },
                            onError = { err ->
                                runOnUiThread {
                                    try { result.error("stt", err, null) }
                                    catch (_: Exception) {}
                                }
                            })
                            ?: result.error("closed", "движок закрыт", null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pn/log")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // периодический дамп Dart-буфера: Downloads/PNote-log.txt
                    // (без дат — всегда один актуальный файл) + путь во вход
                    "writeLog" -> {
                        val text = call.argument<String>("text") ?: ""
                        val ok = PnLog.writeDownloads(
                            "PNote-log.txt", text)
                        // локальная копия — источник для crash-дампа
                        // (файл MediaStore обычным File не прочитать)
                        try {
                            java.io.File(getExternalFilesDir(null),
                                "PNote-log.txt").writeText(text)
                            PnLog.dartDumpPath =
                                java.io.File(getExternalFilesDir(null),
                                    "PNote-log.txt").absolutePath
                        } catch (_: Exception) {}
                        result.success(if (ok)
                            "Downloads/PNote-log.txt" else null)
                    }
                    // Dart считает это фатальным — свой dated-файл
                    "writeCrash" -> {
                        val text = call.argument<String>("text") ?: ""
                        val ts = java.text.SimpleDateFormat(
                            "yyyy-MM-dd-HH-mm-ss", java.util.Locale.US)
                            .format(java.util.Date())
                        val name = "PersonalNotes-error-$ts.txt"
                        PnLog.writeDownloads(name, text)
                        try {
                            PnLog.crashDir().mkdirs()
                            java.io.File(PnLog.crashDir(), name)
                                .writeText(text)
                        } catch (_: Exception) {}
                        result.success(name)
                    }
                    "listCrashes" -> {
                        val dir = PnLog.crashDir()
                        val files: List<java.io.File> =
                            dir.listFiles()?.sortedBy { it.name }
                                ?: emptyList()
                        result.success(files.map { f ->
                            try {
                                f.readText()
                            } catch (_: Exception) {
                                ""
                            }
                        })
                    }
                    else -> result.notImplemented()
                }
            }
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
                            "ramTotal" to mi.totalMem,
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
                    // v1.8.1: перезапуск после установки обновления —
                    // поднимаем launch-интент поверх себя и гасим процесс
                        // (иначе старый процесс висит над только что
                        // установленной версией).
                    "restart" -> {
                        val intent = packageManager
                            .getLaunchIntentForPackage(packageName)
                        if (intent == null) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_CLEAR_TASK)
                        val pi = PendingIntent.getActivity(this, 0, intent,
                            PendingIntent.FLAG_IMMUTABLE or
                                PendingIntent.FLAG_CANCEL_CURRENT)
                        try {
                            pi.send()
                            result.success(true)
                            Runtime.getRuntime().exit(0)
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }
                    // ---- v1.8.0 «Хранить локально»: папка экспорта (SAF) ----
                    "chooseFolder" -> {
                        // ACTION_OPEN_DOCUMENT_TREE даёт persistable-грант:
                        // право записи переживает перезапуск приложения.
                        if (pendingFolderResult != null) {
                            result.error("busy", "Выбор папки уже идёт", null)
                            return@setMethodCallHandler
                        }
                        pendingFolderResult = result
                        val intent =
                            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                        try {
                            startActivityForResult(
                                intent, REQ_PICK_FOLDER)
                        } catch (e: Exception) {
                            pendingFolderResult = null
                            result.error("no_ui", e.message, null)
                        }
                    }
                    "folderInfo" -> {
                        val uri = call.argument<String>("uri")
                        result.success(
                            folderInfo(uri))
                    }
                    "writeToFolder" -> {
                        val uri = call.argument<String>("uri")
                        val name = call.argument<String>("name")
                        val srcPath = call.argument<String>("srcPath")
                        val b64 = call.argument<String>("dataB64")
                        if (uri == null || name == null ||
                            (srcPath == null && b64 == null)) {
                            result.error("args",
                                "uri/name and srcPath|dataB64 required", null)
                            return@setMethodCallHandler
                        }
                        // I/O к DocumentsProvider — это IPC: на фоновой нити
                        // (большой экспорт вешал бы UI), ответ — на UI-нить.
                        // srcPath: читаем готовый временный файл с диска, а не
                        // гоним мегабайты base64 через binder (лимит транзакции).
                        Thread {
                            try {
                                val tree = Uri.parse(uri)
                                val docTree =
                                    androidx.documentfile.provider.DocumentFile
                                        .fromTreeUri(this, tree)
                                    ?: throw Exception("bad tree uri")
                                // АТОМИНАРНО: пишем во временное имя, старый
                                // бэкап удаляем только после успешной записи,
                                // потом переименовываем. Сбой посередине не
                                // оставляет пользователя без прошлой копии.
                                val tmpName = ".pn-tmp-$name"
                                docTree.findFile(tmpName)?.delete()
                                val out = docTree.createFile(
                                    "application/octet-stream", tmpName)
                                    ?: throw Exception(
                                        "папка не разрешила создать файл")
                                contentResolver.openOutputStream(out.uri)?.use { os ->
                                    if (srcPath != null) {
                                        java.io.File(srcPath)
                                            .inputStream().use { it.copyTo(os) }
                                    } else {
                                        os.write(android.util.Base64.decode(
                                            b64, android.util.Base64.NO_WRAP))
                                    }
                                } ?: throw Exception(
                                    "не удалось открыть файл для записи")
                                // новый файл записан и закрыт — теперь можно
                                // убрать старый, потом переименовать новый
                                var overwriteWarn = false
                                docTree.findFile(name)?.let { old ->
                                    if (!old.delete()) overwriteWarn = true
                                }
                                val finalUri = try {
                                    android.provider.DocumentsContract
                                        .renameDocument(contentResolver,
                                            out.uri, name) ?: out.uri
                                } catch (_: Exception) {
                                    out.uri
                                }
                                runOnUiThread {
                                    result.success(mapOf(
                                        "ok" to true,
                                        // если старый файл не удалился —
                                        // честим текстом, новый на месте
                                        "path" to (if (overwriteWarn)
                                            "$name (старая версия не удалена)"
                                        else name)))
                                }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.success(mapOf(
                                        "ok" to false,
                                        "error" to (e.message ?: "write failed")))
                                }
                            }
                        }.start()
                    }
                    "forgetFolder" -> {
                        val uri = call.argument<String>("uri")
                        try {
                            if (uri != null) contentResolver
                                .releasePersistableUriPermission(
                                    Uri.parse(uri),
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                        } catch (_: Exception) {}
                        result.success(true)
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
                // лисенер создаём ТОЛЬКО на API 33+: класс-лямбда этого
                // типа неудержимо грузится и на Android 12 роняет активность
                val listener =
                    KeyguardManager.KeyguardLockedStateListener { locked ->
                        if (locked) deviceWasLocked = true
                    }
                keyguardListener = listener
                km.addKeyguardLockedStateListener(mainExecutor, listener)
            } catch (_: Exception) {}
        }

        // превью в недавних: API 33+ — системный переключатель снимка
        // recents, живые скриншоты остаются разрешены
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            try { setRecentsScreenshotEnabled(false) } catch (_: Exception) {}
        }
    }

    override fun onDestroy() {
        // висящий запрос микрофона — как и с папкой: не вешаем Dart
        pendingMicResult?.let {
            pendingMicResult = null
            try { it.error("cancelled", "Запрос прерван", null) }
            catch (_: Exception) {}
        }
        speech?.dispose()
        speech = null
        // выбор папки прерван уничтожением активности — иначе Dart ждёт
        // ответ MethodChannel вечно (зависший «Выбор папки…»)
        pendingFolderResult?.let {
            pendingFolderResult = null
            try {
                it.error("cancelled", "Выбор папки прерван", null)
            } catch (_: Exception) {}
        }
        try { unregisterReceiver(lockReceiver) } catch (_: Exception) {}
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            try {
                (keyguardListener
                        as? KeyguardManager.KeyguardLockedStateListener)
                    ?.let { keyguardManager?.removeKeyguardLockedStateListener(it) }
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
