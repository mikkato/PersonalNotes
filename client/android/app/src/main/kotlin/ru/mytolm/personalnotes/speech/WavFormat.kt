package ru.mytolm.personalnotes.speech

import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile

/**
 * Минимальный разбор и запись WAV (RIFF/PCM). Нужен, чтобы отдавать в локальный
 * распознаватель ровно тот формат, который он ждёт: 16 кГц, моно, 16 бит.
 */
object WavFormat {

    data class Info(
        val sampleRate: Int,
        val channels: Int,
        val bitsPerSample: Int,
        val dataOffset: Long,
        val dataLength: Long,
    ) {
        val bytesPerFrame: Int get() = channels * (bitsPerSample / 8).coerceAtLeast(1)

        val durationMs: Long
            get() = if (sampleRate > 0 && bytesPerFrame > 0) {
                dataLength / bytesPerFrame * 1000L / sampleRate
            } else {
                0L
            }

        val isPcm16Mono: Boolean get() = channels == 1 && bitsPerSample == 16
    }

    fun readInfo(file: File): Info? = runCatching {
        RandomAccessFile(file, "r").use { raf ->
            val total = raf.length()
            val riff = ByteArray(12)
            if (total < 12 || raf.read(riff) != 12) return null
            if (ascii(riff, 0) != "RIFF" || ascii(riff, 8) != "WAVE") return null

            var position = 12L
            var sampleRate = 0
            var channels = 0
            var bits = 0

            while (position + 8 <= total) {
                raf.seek(position)
                val chunkHeader = ByteArray(8)
                if (raf.read(chunkHeader) != 8) return null
                val id = ascii(chunkHeader, 0)
                val size = uint32(chunkHeader, 4).toLong()
                val body = position + 8

                when (id) {
                    "fmt " -> {
                        val fmt = ByteArray(size.toInt().coerceIn(16, 64))
                        raf.read(fmt)
                        val format = uint16(fmt, 0)
                        if (format != 1 && format != 0xFFFE) return null
                        channels = uint16(fmt, 2)
                        sampleRate = uint32(fmt, 4)
                        bits = uint16(fmt, 14)
                    }

                    "data" -> {
                        if (sampleRate <= 0 || channels <= 0 || bits <= 0) return null
                        val length = minOf(size, total - body).coerceAtLeast(0)
                        return Info(
                            sampleRate = sampleRate,
                            channels = channels,
                            bitsPerSample = bits,
                            dataOffset = body,
                            dataLength = length,
                        )
                    }
                }

                position = body + size + (size % 2)
            }
            null
        }
    }.getOrNull()

    fun pcmData(file: File): ByteArray {
        val info = readInfo(file) ?: throw IllegalArgumentException("Файл не является WAV")
        return RandomAccessFile(file, "r").use { raf ->
            raf.seek(info.dataOffset)
            val bytes = ByteArray(info.dataLength.toInt())
            var read = 0
            while (read < bytes.size) {
                val count = raf.read(bytes, read, bytes.size - read)
                if (count <= 0) break
                read += count
            }
            if (read == bytes.size) bytes else bytes.copyOf(read)
        }
    }

    fun writePcm16(target: File, pcm: ByteArray, sampleRate: Int = 16_000, channels: Int = 1) {
        FileOutputStream(target).use { output ->
            output.write(header(pcm.size, sampleRate, channels))
            output.write(pcm)
        }
    }

    fun header(pcmBytes: Int, sampleRate: Int, channels: Int, bits: Int = 16): ByteArray {
        val byteRate = sampleRate * channels * bits / 8
        val blockAlign = channels * bits / 8
        val header = ByteArray(44)
        putAscii(header, 0, "RIFF")
        putInt(header, 4, 36 + pcmBytes)
        putAscii(header, 8, "WAVE")
        putAscii(header, 12, "fmt ")
        putInt(header, 16, 16)
        putShort(header, 20, 1)
        putShort(header, 22, channels)
        putInt(header, 24, sampleRate)
        putInt(header, 28, byteRate)
        putShort(header, 32, blockAlign)
        putShort(header, 34, bits)
        putAscii(header, 36, "data")
        putInt(header, 40, pcmBytes)
        return header
    }

    /** Дописывает реальные размеры в заголовок уже закрытого файла. */
    fun patchSizes(file: File) {
        val dataBytes = (file.length() - 44).coerceAtLeast(0)
        RandomAccessFile(file, "rw").use { raf ->
            val sizes = ByteArray(8)
            putInt(sizes, 0, (36 + dataBytes).toInt())
            putInt(sizes, 4, dataBytes.toInt())
            raf.seek(4)
            raf.write(sizes, 0, 4)
            raf.seek(40)
            raf.write(sizes, 4, 4)
        }
    }

    private fun ascii(bytes: ByteArray, offset: Int): String =
        String(bytes, offset, 4, Charsets.US_ASCII)

    private fun uint16(bytes: ByteArray, offset: Int): Int =
        (bytes[offset].toInt() and 0xFF) or ((bytes[offset + 1].toInt() and 0xFF) shl 8)

    private fun uint32(bytes: ByteArray, offset: Int): Int =
        (bytes[offset].toInt() and 0xFF) or
            ((bytes[offset + 1].toInt() and 0xFF) shl 8) or
            ((bytes[offset + 2].toInt() and 0xFF) shl 16) or
            ((bytes[offset + 3].toInt() and 0xFF) shl 24)

    private fun putAscii(bytes: ByteArray, offset: Int, value: String) {
        value.toByteArray(Charsets.US_ASCII).copyInto(bytes, offset)
    }

    private fun putInt(bytes: ByteArray, offset: Int, value: Int) {
        bytes[offset] = (value and 0xFF).toByte()
        bytes[offset + 1] = ((value shr 8) and 0xFF).toByte()
        bytes[offset + 2] = ((value shr 16) and 0xFF).toByte()
        bytes[offset + 3] = ((value shr 24) and 0xFF).toByte()
    }

    private fun putShort(bytes: ByteArray, offset: Int, value: Int) {
        bytes[offset] = (value and 0xFF).toByte()
        bytes[offset + 1] = ((value shr 8) and 0xFF).toByte()
    }
}
