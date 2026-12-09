package ru.mytolm.personalnotes.speech

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import kotlin.concurrent.thread
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Запись с микрофона сразу в WAV 16 кГц / моно / 16 бит — формат, который
 * принимает Vosk. Один экземпляр = одна запись.
 */
class WavRecorder(
    private val target: File,
    private val sampleRate: Int = SpeechCatalog.SAMPLE_RATE,
    private val maxSeconds: Int = 180,
) {

    private var record: AudioRecord? = null
    private var worker: Thread? = null

    @Volatile
    private var running = false

    /** Текущая громкость 0..1 для индикатора в интерфейсе. */
    @Volatile
    var amplitude: Float = 0f
        private set

    val isRunning: Boolean get() = running

    val startedAt: Long = System.currentTimeMillis()

    @SuppressLint("MissingPermission")
    fun start() {
        check(!running) { "Запись уже идёт" }
        target.parentFile?.mkdirs()
        val minBuffer = AudioRecord.getMinBufferSize(
            sampleRate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        require(minBuffer > 0) { "Микрофон не поддерживает запись $sampleRate Гц" }
        val bufferSize = maxOf(minBuffer * 2, 8_192)
        val recorder = AudioRecord(
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            sampleRate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
            bufferSize,
        )
        check(recorder.state == AudioRecord.STATE_INITIALIZED) { "Микрофон недоступен" }
        recorder.startRecording()
        record = recorder
        running = true
        val limitBytes = maxSeconds * sampleRate * 2

        worker = thread(name = "agk-wav-recorder", isDaemon = true) {
            val buffer = ByteArray(bufferSize)
            var written = 0
            try {
                FileOutputStream(target).use { output ->
                    output.write(WavFormat.header(0, sampleRate, 1))
                    while (running && written < limitBytes) {
                        val read = recorder.read(buffer, 0, buffer.size)
                        if (read <= 0) continue
                        val size = minOf(read, limitBytes - written)
                        output.write(buffer, 0, size)
                        written += size
                        amplitude = rms(buffer, size)
                    }
                }
            } catch (error: Throwable) {
                Log.e("AgkAgent", "wav recorder failed", error)
            } finally {
                running = false
                runCatching { recorder.stop() }
                runCatching { recorder.release() }
                runCatching { WavFormat.patchSizes(target) }
                record = null
                amplitude = 0f
            }
        }
    }

    /** Останавливает запись, ждёт финализации WAV. */
    fun stop(): File {
        running = false
        worker?.join(4_000)
        runCatching { WavFormat.patchSizes(target) }
        return target
    }

    fun cancel() {
        running = false
        worker?.join(1_000)
        runCatching { target.delete() }
    }

    fun durationMs(): Long = WavFormat.readInfo(target)?.durationMs ?: 0L

    private fun rms(buffer: ByteArray, size: Int): Float {
        var sum = 0.0
        var frames = 0
        var index = 0
        while (index + 1 < size) {
            val sample = ((buffer[index + 1].toInt() shl 8) or (buffer[index].toInt() and 0xFF)).toShort()
            sum += (sample.toDouble() / Short.MAX_VALUE) * (sample.toDouble() / Short.MAX_VALUE)
            frames++
            index += 2
        }
        if (frames == 0) return 0f
        return sqrt(sum / frames).toFloat().coerceIn(0f, 1f)
    }
}
