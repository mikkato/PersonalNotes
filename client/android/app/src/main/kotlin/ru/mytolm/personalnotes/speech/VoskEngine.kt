package ru.mytolm.personalnotes.speech

import android.util.Log
import org.vosk.Model
import org.vosk.Recognizer
import java.io.Closeable
import java.io.File

/**
 * Локальное распознавание через Vosk (Kaldi, офлайн) — резервный движок
 * (перенос VoskSpeechRecognizer из Fieldpilot core/media, упрощённый:
 * диктовке нужен только сплошной текст, без таймкодов слов).
 * Модель загружается один раз (~300 МБ RAM на small-ru), распознаватель
 * создаётся на каждый запрос. Вход: WAV 16 кГц, моно, 16 бит.
 */
class VoskEngine(private val modelDir: File) : Closeable {

    private var model: Model? = null
    private val lock = Any()

    @Synchronized
    fun prepare() {
        if (model != null) return
        require(modelDir.isDirectory) { "Модель не установлена: ${modelDir.path}" }
        model = Model(modelDir.absolutePath)
    }

    /** Расшифровка WAV в сплошной текст. */
    fun recognize(wav: File): String {
        val info = WavFormat.readInfo(wav)
            ?: throw IllegalArgumentException("файл не является WAV")
        require(info.isPcm16Mono) { "нужен WAV моно 16 бит" }
        prepare()
        val loaded = synchronized(lock) { model } ?: error("модель не загружена")
        val sb = StringBuilder()
        Recognizer(loaded, SpeechCatalog.SAMPLE_RATE.toFloat()).use { recognizer ->
            val pcm = WavFormat.pcmData(wav)
            var offset = 0
            while (offset < pcm.size) {
                val size = minOf(CHUNK, pcm.size - offset)
                val chunk = pcm.copyOfRange(offset, offset + size)
                if (recognizer.acceptWaveForm(chunk, chunk.size)) {
                    appendText(sb, recognizer.result)
                }
                offset += size
            }
            appendText(sb, recognizer.finalResult)
        }
        return sb.toString().replace(Regex("\\s+"), " ").trim()
    }

    private fun appendText(target: StringBuilder, json: String) {
        val text = runCatching {
            org.json.JSONObject(json).optString("text").trim()
        }.getOrDefault("")
        if (text.isEmpty()) return
        if (target.isNotEmpty()) target.append(' ')
        target.append(text)
    }

    @Synchronized
    override fun close() {
        runCatching { model?.close() }
            .onFailure { Log.w("PnSpeech", "vosk model close", it) }
        model = null
    }

    private companion object {
        const val CHUNK = 8_000
    }
}
