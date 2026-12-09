package ru.mytolm.personalnotes.speech

/** Движок распознавания: у каждого своя модель и свой рантайм. */
enum class EngineKind { VOSK, SHERPA }

/** Формат доставки модели. */
enum class SpeechArchive { ZIP, NONE }

/** Файл модели при прямой загрузке: адрес и путь внутри папки модели. */
data class ModelFile(val url: String, val path: String)

/**
 * Каталог локальных STT-моделей (перенос из Fieldpilot, core/media speech).
 * Модель скачивается по требованию пользователем, в APK не входит.
 * GigaAM v3 CTC (Сбер, nemo-ctc int8) — основная, лучшее качество на русской
 * речи; Vosk Small Ru — офлайн-запас на случай, когда GigaAM не скачалась
 * (HuggingFace недоступен). Звук не покидает устройство.
 */
data class SpeechModel(
    val id: String,
    val title: String,
    val note: String,
    val approxMb: Int,
    val engine: EngineKind = EngineKind.SHERPA,
    val archive: SpeechArchive = SpeechArchive.NONE,
    val zipUrl: String = "",
    val fileName: String = "",
    /** Пусто — проверка суммы не выполняется. */
    val sha256: String = "",
    val files: List<ModelFile> = emptyList(),
) {
    /** Пути, без которых модель не заработает (структура Kaldi у Vosk). */
    val requiredPaths: List<String>
        get() = when (engine) {
            EngineKind.VOSK ->
                listOf("am/final.mdl", "conf/model.conf", "ivector/final.ie")
            EngineKind.SHERPA -> emptyList()
        }
}

object SpeechCatalog {

    val gigaamV3 = SpeechModel(
        id = "gigaam-v3-ctc",
        title = "GigaAM v3 CTC (Сбер, int8)",
        note = "Основная: лучшее качество на русской речи; ~120 МБ (HuggingFace)",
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

    /**
     * vosk-model-small-ru-0.22 (Kaldi, Apache-2.0) — офлайн-запас: лёгкая,
     * ставится с зеркала GitHub, если HuggingFace недоступен. Качество ниже.
     * Официальный хост alphacephei.com из сетей АГК недоступен, поэтому
     * используется зеркало на raw.githubusercontent.com.
     */
    val voskSmallRu = SpeechModel(
        id = "vosk-small-ru",
        title = "Vosk Small Ru 0.22 (запас)",
        note = "Запасная: качается с зеркала GitHub, если HuggingFace недоступен; качество ниже (~46 МБ)",
        approxMb = 46,
        engine = EngineKind.VOSK,
        archive = SpeechArchive.ZIP,
        zipUrl = "https://raw.githubusercontent.com/kercre123/vosk-models/main/vosk-model-small-ru-0.22.zip",
        fileName = "vosk-model-small-ru-0.22.zip",
        sha256 = "961d5ff98a17f4aa6de69864d0aa71fa5bac682301d2b5d17a3f24c5c99a46d4",
    )

    /** Порядок задаёт приоритет выбора, когда выбранная модель не установлена. */
    val all = listOf(gigaamV3, voskSmallRu)

    fun byId(id: String): SpeechModel? = all.firstOrNull { it.id == id }

    /** Формат, который ждёт распознаватель: 16 кГц, моно, 16 бит. */
    const val SAMPLE_RATE = 16_000
}
