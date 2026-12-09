package ru.mytolm.personalnotes.speech

import android.os.Handler
import android.os.Looper
import android.util.Log
import com.k2fsa.sherpa.onnx.FeatureConfig
import com.k2fsa.sherpa.onnx.OfflineModelConfig
import com.k2fsa.sherpa.onnx.OfflineNemoEncDecCtcModelConfig
import com.k2fsa.sherpa.onnx.OfflineRecognizer
import com.k2fsa.sherpa.onnx.OfflineRecognizerConfig
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import kotlin.concurrent.thread

/**
 * Точка входа диктовки (перенос механики LocalSpeech/SpeechModelInstaller из
 * Fieldpilot core/media, без coroutines/Vosk — только sherpa-onnx).
 *
 * Один экземпляр на приложение (главная нить Activity). Долгие операции —
 * фоновые треды, ответы/прогресс — через колбэк [toDart] на главной нити.
 * Распознаватель держится между запросами и освобождается после простоя.
 */
class SpeechEngine(
    private val filesRoot: File,
    /** отправка событий в Dart (invokeMethod на канале pn/speech), главная нить */
    private val toDart: (String, Map<String, Any?>) -> Unit,
) {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val root: File get() = File(filesRoot, "speech")

    /**
     * sherpa .so есть только для arm64-v8a (abiFilters допускает и
     * armeabi-v7a): на 32-битном устройстве загрузка падает — диктовка
     * честно сообщает об этом вместо краха всего приложения.
     */
    val nativeAvailable: Boolean = try {
        System.loadLibrary("sherpa-onnx-jni")
        true
    } catch (_: Throwable) {
        false
    }

    // ---- распознаватель (ленивая загрузка, idle-release) ----
    @Volatile private var recognizer: OfflineRecognizer? = null
    @Volatile private var recognizerLoadedAt = 0L
    private val loadLock = Any()
    private val idleRelease = Runnable {
        synchronized(loadLock) {
            if (recognizer != null &&
                System.currentTimeMillis() - recognizerLoadedAt > IDLE_RELEASE_MS) {
                runCatching { recognizer?.release() }
                recognizer = null
                Log.i("PnSpeech", "recognizer released (idle)")
            }
        }
    }

    private fun ensureRecognizer(modelDir: File) {
        synchronized(loadLock) {
            if (recognizer != null) {
                recognizerLoadedAt = System.currentTimeMillis()
                mainHandler.removeCallbacks(idleRelease)
                mainHandler.postDelayed(idleRelease, IDLE_RELEASE_MS)
                return
            }
            val tokens = File(modelDir, "tokens.txt")
            val weights = modelDir.listFiles()?.firstOrNull {
                it.name.endsWith(".onnx", true)
            } ?: error("в модели нет .onnx весов")
            require(tokens.isFile && weights.isFile) { "Модель не установлена" }
            val modelConfig = OfflineModelConfig(
                tokens = tokens.absolutePath,
                numThreads = 2,
                debug = false,
                provider = "cpu",
            ).also { it.nemo = OfflineNemoEncDecCtcModelConfig(model = weights.absolutePath) }
            recognizer = OfflineRecognizer(
                config = OfflineRecognizerConfig(
                    featConfig = FeatureConfig(
                        sampleRate = SpeechCatalog.SAMPLE_RATE,
                        featureDim = 80,
                    ),
                    modelConfig = modelConfig,
                ),
            )
            recognizerLoadedAt = System.currentTimeMillis()
            mainHandler.postDelayed(idleRelease, IDLE_RELEASE_MS)
        }
    }

    /** Расшифровка WAV 16к/моно/16бит. Фоновая нить; текст — в onSuccess. */
    fun transcribe(
        wavPath: String,
        modelId: String,
        onSuccess: (String) -> Unit,
        onError: (String) -> Unit,
    ) {
        val model = SpeechCatalog.byId(modelId)
            ?: return onError("неизвестная модель: $modelId")
        val dir = dir(model)
        if (!isInstalled(model)) return onError("модель не установлена: ${model.id}")
        thread(name = "pn-transcribe") {
            try {
                val wav = File(wavPath)
                val info = WavFormat.readInfo(wav)
                    ?: return@thread onError("файл не является WAV")
                require(info.isPcm16Mono) { "нужен WAV моно 16 бит" }
                ensureRecognizer(dir)
                val sb = StringBuilder()
                // нарезка по тишине (перенос SpeechChunker из Fieldpilot):
                // целая длинная запись в движок не подаётся целиком
                SpeechChunker.chunk(
                    file = wav,
                    dataOffset = info.dataOffset,
                    dataLength = info.dataLength,
                    sampleRate = info.sampleRate,
                ) { _, samples ->
                    synchronized(loadLock) {
                        val engine = recognizer ?: error("recognizer released")
                        val stream = engine.createStream()
                        try {
                            stream.acceptWaveform(
                                samples, SpeechCatalog.SAMPLE_RATE)
                            engine.decode(stream)
                            val text =
                                engine.getResult(stream).text.trim()
                            if (text.isNotEmpty()) {
                                if (sb.isNotEmpty()) sb.append(' ')
                                sb.append(text)
                            }
                        } finally {
                            runCatching { stream.release() }
                        }
                    }
                }
                mainHandler.post { onSuccess(sb.toString().trim()) }
            } catch (t: Throwable) {
                Log.e("PnSpeech", "transcribe failed", t)
                mainHandler.post { onError(t.message ?: "ошибка распознавания") }
            }
        }
    }

    // ---- установка модели (скачивание с докачкой .part) ----
    @Volatile private var downloadActive = false
    @Volatile private var downloadCancel = false

    fun modelStatus(): List<Map<String, Any?>> = SpeechCatalog.all.map { m ->
        val installed = nativeAvailable && isInstalled(m)
        mapOf(
            "id" to m.id,
            "title" to m.title,
            "note" to if (nativeAvailable) m.note
            else "недоступно на этом процессоре (нужен 64-битный ARM)",
            "approxMb" to m.approxMb,
            "installed" to installed,
            "bytes" to if (installed) dirBytes(dir(m)) else partialBytes(m),
        )
    }

    fun isInstalled(model: SpeechModel): Boolean {
        val target = dir(model)
        if (!target.isDirectory) return false
        return model.files.all {
            val f = File(target, it.path); f.isFile && f.length() > 0
        }
    }

    fun install(modelId: String) {
        if (downloadActive) return
        val model = SpeechCatalog.byId(modelId) ?: return
        thread(name = "pn-model-install") {
            downloadActive = true
            downloadCancel = false
            try {
                installFiles(model)
            } catch (t: Throwable) {
                emit("installEvent",
                    mapOf("id" to modelId, "status" to "failed",
                        "error" to (t.message ?: "ошибка загрузки")))
            } finally {
                downloadActive = false
            }
        }
    }

    fun cancelInstall() {
        downloadCancel = true
    }

    fun deleteModel(modelId: String) {
        val model = SpeechCatalog.byId(modelId) ?: return
        runCatching { dir(model).deleteRecursively() }
        synchronized(loadLock) {
            runCatching { recognizer?.release() }
            recognizer = null
        }
    }

    private fun installFiles(model: SpeechModel) {
        val target = dir(model)
        target.mkdirs()
        if (isInstalled(model)) {
            emit("installEvent",
                mapOf("id" to model.id, "status" to "installed"))
            return
        }
        val sizes = model.files.map { item ->
            val d = File(target, item.path)
            if (d.isFile && d.length() > 0) d.length() else remoteSize(item.url)
        }
        val totalBytes = sizes.sum()
        var baseDone = 0L
        for ((index, item) in model.files.withIndex()) {
            if (downloadCancel) {
                emit("installEvent",
                    mapOf("id" to model.id, "status" to "cancelled"))
                return
            }
            val dest = File(target, item.path)
            if (dest.isFile && dest.length() > 0) {
                baseDone += dest.length()
                continue
            }
            val failure = downloadTo(item.url, File(dest.path + ".part"), dest) { done ->
                emit("installEvent", mapOf(
                    "id" to model.id, "status" to "progress",
                    "done" to baseDone + done,
                    "total" to if (totalBytes > 0) totalBytes
                    else model.files.size.toLong(),
                    "unit" to if (totalBytes > 0) "bytes" else "files",
                ))
            }
            if (failure != null) {
                emit("installEvent", mapOf(
                    "id" to model.id, "status" to "failed",
                    "error" to "${item.path}: $failure"))
                return
            }
            baseDone += dest.length()
        }
        val missing = model.files.filterNot { File(target, it.path).length() > 0 }
        if (missing.isNotEmpty()) {
            emit("installEvent", mapOf(
                "id" to model.id, "status" to "failed",
                "error" to "не загружены: ${
                    missing.joinToString { it.path }}"))
            return
        }
        emit("installEvent",
            mapOf("id" to model.id, "status" to "installed"))
    }

    /** null — успех. Range-докачка с .part (механика Fieldpilot). */
    private fun downloadTo(
        url: String, part: File, dest: File,
        onProgress: (Long) -> Unit,
    ): String? {
        var connection: HttpURLConnection? = null
        try {
            val existing = if (part.isFile) part.length() else 0L
            connection = (URL(url).openConnection() as HttpURLConnection).apply {
                connectTimeout = 20_000
                readTimeout = 60_000
                instanceFollowRedirects = true
                setRequestProperty("User-Agent", "PersonalNotes/1.9")
                if (existing > 0) setRequestProperty("Range", "bytes=$existing-")
            }
            val resumed =
                existing > 0 && connection.responseCode == HttpURLConnection.HTTP_PARTIAL
            if (existing > 0 && !resumed) part.delete()
            if (connection.responseCode !in 200..299) {
                return "HTTP ${connection.responseCode}"
            }
            var downloaded = if (resumed) existing else 0L
            connection.inputStream.use { input ->
                java.io.FileOutputStream(part, resumed).use { output ->
                    val buffer = ByteArray(256 * 1024)
                    while (true) {
                        if (downloadCancel) return "отменено"
                        val read = input.read(buffer)
                        if (read < 0) break
                        output.write(buffer, 0, read)
                        downloaded += read
                        onProgress(downloaded)
                    }
                }
            }
            if (downloaded <= 0L) return "пустой ответ"
            if (!part.renameTo(dest)) return "не удалось сохранить файл"
            return null
        } catch (t: Throwable) {
            return t.message ?: "ошибка загрузки"
        } finally {
            connection?.disconnect()
        }
    }

    private fun remoteSize(url: String): Long = try {
        (URL(url).openConnection() as HttpURLConnection).apply {
            connectTimeout = 10_000
            readTimeout = 10_000
            requestMethod = "HEAD"
            instanceFollowRedirects = true
            setRequestProperty("User-Agent", "PersonalNotes/1.9")
        }.let {
            val n = it.contentLengthLong
            it.disconnect()
            if (n > 0) n else 0L
        }
    } catch (_: Throwable) {
        0L
    }

    // ---- push-to-talk запись ----
    @Volatile private var recorder: WavRecorder? = null

    fun recordStart(cacheRoot: File): Map<String, Any?> {
        if (recorder?.isRunning == true) return mapOf("ok" to false,
            "error" to "запись уже идёт")
        val dir = File(cacheRoot, "voice").apply { mkdirs() }
        val target = File(dir, "voice-${System.currentTimeMillis()}.wav")
        return try {
            val r = WavRecorder(target, maxSeconds = MAX_DICTATE_SECONDS)
            r.start()
            recorder = r
            mapOf("ok" to true)
        } catch (t: Throwable) {
            mapOf("ok" to false, "error" to (t.message ?: "микрофон недоступен"))
        }
    }

    /** @return null — отменено/не шло; иначе path + durationMs. */
    fun recordStop(): Map<String, Any?>? {
        val r = recorder ?: return null
        recorder = null
        val file = r.stop()
        val ms = r.durationMs()
        if (!file.isFile || ms < MIN_DICTATE_MS) {
            runCatching { file.delete() }
            return null
        }
        return mapOf("path" to file.absolutePath, "durationMs" to ms)
    }

    fun recordCancel() {
        val r = recorder ?: return
        recorder = null
        r.cancel()
    }

    fun amplitude(): Float = recorder?.amplitude ?: 0f

    // ---- утилиты ----
    private fun dir(model: SpeechModel) = File(root, model.id)

    private fun dirBytes(dir: File): Long =
        dir.walkTopDown().filter { it.isFile }.sumOf { it.length() }

    private fun partialBytes(model: SpeechModel): Long {
        val target = dir(model)
        return model.files.sumOf { item ->
            val done = File(target, item.path)
            if (done.isFile) done.length()
            else File(target, item.path + ".part")
                .let { if (it.isFile) it.length() else 0L }
        }
    }

    private fun emit(method: String, args: Map<String, Any?>) =
        mainHandler.post { toDart(method, args) }

    fun dispose() {
        recordCancel()
        downloadCancel = true
        synchronized(loadLock) {
            runCatching { recognizer?.release() }
            recognizer = null
        }
    }

    private companion object {
        const val IDLE_RELEASE_MS = 180_000L
        const val MAX_DICTATE_SECONDS = 180
        const val MIN_DICTATE_MS = 400L
    }
}
