package ru.mytolm.personalnotes.speech

import java.io.File
import java.io.RandomAccessFile
import kotlin.math.sqrt

/**
 * Нарезка длинного WAV на куски для офлайн-распознавания.
 *
 * Офлайн-распознаватель не должен получать целую 30-минутную запись одним
 * потоком: это перерасход памяти и пустые результаты. Файл режется не чаще,
 * чем раз в [MAX_CHUNK_MS], — но границы ставятся в тишине, чтобы не резать
 * слово: вокруг плановой границы ищется окно с минимальной энергией в радиусе
 * [SEARCH_MS]. Чтение потоковое (окна по [WINDOW_MS]): файл целиком в память
 * не загружается никогда.
 *
 * Класс чистая JVM-логика (java.io), покрыт юнит-тестами.
 */
object SpeechChunker {

    /** Верх куска: дольше одному офлайн-вызову не отдаём. */
    const val MAX_CHUNK_MS = 25_000L

    /** Окно оценки энергии. */
    const val WINDOW_MS = 100

    /** Насколько далеко от плановой границы ищем тишину. */
    const val SEARCH_MS = 4_000L

    /** Куски короче этого не отдаём: слишком частая нарезка хуже, чем длинный кусок. */
    const val MIN_CHUNK_MS = 5_000L

    /** Хвост короче этого доклеиваем к предыдущему куску. */
    const val MIN_TAIL_MS = 2_000L

    /**
     * Режет PCM-данные WAV-файла и передаёт каждый кусок в [onChunk] как
     * FloatArray сэмплов и старт куска в миллисекундах. Обработка последовательная.
     */
    fun chunk(
        file: File,
        dataOffset: Long,
        dataLength: Long,
        sampleRate: Int,
        onChunk: (startMs: Long, samples: FloatArray) -> Unit,
    ) {
        val totalFrames = dataLength / 2
        if (totalFrames <= 0) return
        val durationMs = totalFrames * 1000L / sampleRate
        if (durationMs <= MAX_CHUNK_MS) {
            onChunk(0L, readSamples(file, dataOffset, totalFrames))
            return
        }

        // Проход 1: энергия окон (для 30 минут это ~18 000 чисел, не сэмплы).
        val energies = windowEnergies(file, dataOffset, totalFrames, sampleRate)

        // Проход 2: границы — плановая точка, сдвинутая к самой тихой окну рядом.
        val boundaries = frameBoundaries(energies, totalFrames, sampleRate, durationMs)

        // Проход 3: куски. Кусков на один больше, чем границ.
        var framesRead = 0L
        for (index in 0..boundaries.size) {
            val startFrame = if (index == 0) 0L else boundaries[index - 1]
            val endFrame = if (index == boundaries.size) totalFrames else boundaries[index]
            if (endFrame <= startFrame) continue
            val count = (endFrame - startFrame).toInt()
            val startMs = startFrame * 1000L / sampleRate
            onChunk(startMs, readSamples(file, dataOffset + startFrame * 2, count.toLong()))
            framesRead = endFrame
        }
        check(framesRead == totalFrames) { "нарезка покрыла не весь файл" }
    }

    /** RMS каждой [WINDOW_MS]-пачки, поток по 64 КБ. */
    private fun windowEnergies(file: File, dataOffset: Long, totalFrames: Long, sampleRate: Int): FloatArray {
        val windowFrames = (sampleRate * WINDOW_MS / 1000L).toInt().coerceAtLeast(1)
        val windows = ((totalFrames + windowFrames - 1) / windowFrames).toInt()
        val energies = FloatArray(windows)
        RandomAccessFile(file, "r").use { raf ->
            raf.seek(dataOffset)
            val buffer = ByteArray(windowFrames * 2)
            var window = 0
            while (window < windows) {
                val want = minOf(buffer.size.toLong(), (totalFrames - window.toLong() * windowFrames) * 2).toInt()
                if (want <= 0) break
                var read = 0
                while (read < want) {
                    val count = raf.read(buffer, read, want - read)
                    if (count <= 0) break
                    read += count
                }
                if (read <= 0) break
                var sum = 0.0
                var counted = 0
                var offset = 0
                while (offset + 1 < read) {
                    val sample = ((buffer[offset].toInt() and 0xFF) or (buffer[offset + 1].toInt() shl 8)).toShort()
                    sum += sample.toDouble() * sample.toDouble()
                    counted++
                    offset += 2
                }
                energies[window] = if (counted > 0) sqrt(sum / counted).toFloat() else 0f
                window++
            }
        }
        return energies
    }

    /** Границы кусков в номерах кадров: последние кадры первого..предпоследнего кусков. */
    private fun frameBoundaries(
        energies: FloatArray,
        totalFrames: Long,
        sampleRate: Int,
        durationMs: Long,
    ): List<Long> {
        val framesPerWindow = (sampleRate * WINDOW_MS / 1000L).coerceAtLeast(1L)
        val searchWindows = (SEARCH_MS / WINDOW_MS).toInt()
        val result = mutableListOf<Long>()
        var lastBoundaryFrame = 0L
        var targetMs = MAX_CHUNK_MS
        while (targetMs < durationMs - MIN_TAIL_MS) {
            val targetWindow = ((targetMs * sampleRate / 1000L) / framesPerWindow).toInt()
            val from = (targetWindow - searchWindows).coerceAtLeast(0)
            val to = (targetWindow + searchWindows).coerceAtMost(energies.size - 1)
            // самая тихая точка в радиусе поиска (не ближе MIN_CHUNK_MS от прошлой границы)
            val minWindowAllowed = (((lastBoundaryFrame + MIN_CHUNK_MS * sampleRate / 1000L)) / framesPerWindow).toInt()
            var best = targetWindow
            var bestEnergy = Float.MAX_VALUE
            for (window in from..to) {
                if (window < minWindowAllowed) continue
                if (energies[window] < bestEnergy) {
                    bestEnergy = energies[window]
                    best = window
                }
            }
            val boundaryFrame = (best.toLong() * framesPerWindow).coerceIn(lastBoundaryFrame + 1, totalFrames - 1)
            if (boundaryFrame <= lastBoundaryFrame) {
                targetMs += MAX_CHUNK_MS
                continue
            }
            result += boundaryFrame
            lastBoundaryFrame = boundaryFrame
            targetMs = lastBoundaryFrame * 1000L / sampleRate + MAX_CHUNK_MS
        }
        return result
    }

    private fun readSamples(file: File, byteOffset: Long, frames: Long): FloatArray {
        val pcm = ByteArray((frames * 2).toInt())
        var read = 0
        RandomAccessFile(file, "r").use { raf ->
            raf.seek(byteOffset)
            while (read < pcm.size) {
                val count = raf.read(pcm, read, pcm.size - read)
                if (count <= 0) break
                read += count
            }
        }
        return FloatArray(read / 2) { index ->
            val low = pcm[index * 2].toInt() and 0xFF
            val high = pcm[index * 2 + 1].toInt()
            ((high shl 8) or low).toShort() / 32768.0f
        }
    }
}
