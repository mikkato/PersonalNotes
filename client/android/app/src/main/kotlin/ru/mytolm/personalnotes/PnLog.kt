package ru.mytolm.personalnotes

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * v1.9.14: полевые логи в Downloads для диагностики «запустилось и закрылось».
 *
 *  • UncaughtExceptionHandler ставится ДО любого Flutter-кода (из PnApp),
 *    пишет PersonalNotes-crash-<дата>.txt в Downloads: устройство/версия,
 *    полный стек, хвост logcat, последний Dart-дамп. Скапливать logcat
 *    своему приложению разрешено без разрешений.
 *  • Downloads: API 29+ — MediaStore (свой файл с тем же именем удаляется и
 *    создаётся заново — один актуальный лог), API < 29 — прямой File (там это
 *    законно). Писать в Downloads без разрешения — можно, это «мусорная
 *    корзина» внешнего хранилища.
 *  • Параллельно crash пишется во внутренний filesDir/crash/ — если Huawei
 *    обрубил Downloads, журнал подхватит файл при следующем старте.
 */
object PnLog {

    @Volatile
    var dartDumpPath: String? = null

    private lateinit var appCtx: Context
    private var installed = false

    fun init(ctx: Context) {
        if (installed) return
        installed = true
        appCtx = ctx.applicationContext
        val prev = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { t, e ->
            try { saveCrash(e) } catch (_: Throwable) {}
            prev?.uncaughtException(t, e)
        }
    }

    /** true — файл лёг в публичный Downloads. */
    fun writeDownloads(name: String, text: String): Boolean {
        val bytes = text.toByteArray()
        return try {
            if (Build.VERSION.SDK_INT >= 29) {
                val ext = MediaStore.Downloads.EXTERNAL_CONTENT_URI
                try {
                    appCtx.contentResolver.delete(
                        ext,
                        "${MediaStore.MediaColumns.DISPLAY_NAME} = ?",
                        arrayOf(name))
                } catch (_: Exception) {}
                val v = ContentValues().apply {
                    put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                    put(MediaStore.MediaColumns.MIME_TYPE, "text/plain")
                    put(
                        MediaStore.MediaColumns.RELATIVE_PATH,
                        Environment.DIRECTORY_DOWNLOADS)
                }
                val uri: Uri =
                    appCtx.contentResolver.insert(ext, v) ?: return false
                appCtx.contentResolver.openOutputStream(uri)
                    ?.use { it.write(bytes) } ?: return false
                true
            } else {
                @Suppress("DEPRECATION")
                val dir = Environment.getExternalStoragePublicDirectory(
                    Environment.DIRECTORY_DOWNLOADS)
                if (!dir.exists()) dir.mkdirs()
                File(dir, name).writeBytes(bytes)
                true
            }
        } catch (_: Throwable) {
            false
        }
    }

    fun crashDir(): File = File(appCtx.filesDir, "crash")

    private fun saveCrash(e: Throwable) {
        val sw = StringWriter()
        e.printStackTrace(PrintWriter(sw))
        val sb = StringBuilder()
        sb.append("PersonalNotes CRASH @ ").append(Date()).append('\n')
        sb.append("device: ").append(Build.MANUFACTURER)
            .append(' ').append(Build.MODEL)
            .append(" · android ").append(Build.VERSION.RELEASE)
            .append(" (sdk ").append(Build.VERSION.SDK_INT).append(")\n")
        try {
            val pi = appCtx.packageManager
                .getPackageInfo(appCtx.packageName, 0)
            sb.append("version: ").append(pi.versionName)
                .append(" (build ")
                .append(if (Build.VERSION.SDK_INT >= 28)
                    pi.longVersionCode else pi.versionCode)
                .append(")\n")
        } catch (_: Exception) {}
        sb.append("\n--- exception ---\n").append(sw)
        try {
            val p = Runtime.getRuntime().exec(
                arrayOf("logcat", "-d", "-t", "400"))
            sb.append("\n--- logcat tail ---\n")
            p.inputStream.bufferedReader().useLines { seq ->
                seq.forEach { l -> sb.append(l).append('\n') }
            }
            p.waitFor()
        } catch (_: Exception) {}
        try {
            dartDumpPath?.let { path ->
                val src = File(path)
                if (src.exists()) {
                    sb.append("\n--- app log (последний Dart-дамп) ---\n")
                    src.bufferedReader().useLines { seq ->
                        seq.forEach { l -> sb.append(l).append('\n') }
                    }
                }
            }
        } catch (_: Exception) {}
        val ts = SimpleDateFormat(
            "yyyy-MM-dd-HH-mm-ss", Locale.US).format(Date())
        val name = "PersonalNotes-crash-$ts.txt"
        try { writeDownloads(name, sb.toString()) } catch (_: Throwable) {}
        try {
            val out = crashDir()
            out.mkdirs()
            File(out, name).writeText(sb.toString())
        } catch (_: Exception) {}
    }
}
