package ru.mytolm.personalnotes.speech

/**
 * Каталог локальных STT-моделей (перенос из Fieldpilot, core/media speech).
 * Модель скачивается по требованию пользователем, в APK не входит.
 * GigaAM v3 CTC (Сбер, nemo-ctc int8) — лучшее качество на русской речи,
 * звук не покидает устройство.
 */
data class ModelFile(val url: String, val path: String)

data class SpeechModel(
    val id: String,
    val title: String,
    val note: String,
    val files: List<ModelFile>,
    val approxMb: Int,
)

object SpeechCatalog {

    val gigaamV3 = SpeechModel(
        id = "gigaam-v3-ctc",
        title = "GigaAM v3 CTC (Сбер, int8)",
        note = "Русская речь; ~120 МБ; звук не покидает устройство",
        approxMb = 120,
        files = listOf(
            ModelFile(
                url = "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-ctc-giga-am-russian-2024-10-24/resolve/main/model.int8.onnx",
                path = "model.int8.onnx",
            ),
            ModelFile(
                url = "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-ctc-giga-am-russian-2024-10-24/resolve/main/tokens.txt",
                path = "tokens.txt",
            ),
        ),
    )

    val all = listOf(gigaamV3)

    fun byId(id: String): SpeechModel? = all.firstOrNull { it.id == id }

    /** Формат, который ждёт распознаватель: 16 кГц, моно, 16 бит. */
    const val SAMPLE_RATE = 16_000
}
