import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../llm/llm_client.dart';
import '../util/applog.dart';

/// v1.9.7: диктовка (push-to-talk) поверх локального STT sherpa-onnx.
/// Нативная часть — канал pn/speech (MainActivity + speech/SpeechEngine.kt,
/// перенос механизма из Fieldpilot core/media).

class SttModel {
  final String id;
  final String title;
  final String note;
  final int approxMb;
  final bool installed;

  /// байты: установленной модели или докачанной части (.part)
  final int bytes;
  const SttModel(
      {required this.id,
      required this.title,
      required this.note,
      required this.approxMb,
      required this.installed,
      required this.bytes});

  static SttModel fromMap(Map m) => SttModel(
        id: m['id'] as String? ?? '',
        title: m['title'] as String? ?? '',
        note: m['note'] as String? ?? '',
        approxMb: (m['approxMb'] as num?)?.toInt() ?? 0,
        installed: m['installed'] == true,
        bytes: (m['bytes'] as num?)?.toInt() ?? 0,
      );
}

/// Событие скачивания модели из нативного слоя.
class SttInstallEvent {
  final String id;
  final String status; // progress|installed|failed|cancelled
  final int done;
  final int total;
  final String unit; // bytes|files
  final String? error;
  const SttInstallEvent(this.id, this.status,
      {this.done = 0, this.total = 0, this.unit = 'bytes', this.error});
}

class SpeechService {
  static const channel = MethodChannel('pn/speech');

  final _events = StreamController<SttInstallEvent>.broadcast();
  Stream<SttInstallEvent> get events => _events.stream;

  SpeechService() {
    channel.setMethodCallHandler(_onNative);
  }

  Future<dynamic> _onNative(MethodCall call) async {
    if (call.method == 'installEvent') {
      final m = Map.of(call.arguments as Map);
      _events.add(SttInstallEvent(
        m['id'] as String? ?? '',
        m['status'] as String? ?? '',
        done: (m['done'] as num?)?.toInt() ?? 0,
        total: (m['total'] as num?)?.toInt() ?? 0,
        unit: m['unit'] as String? ?? 'bytes',
        error: m['error'] as String?,
      ));
    }
    return null;
  }

  void dispose() => _events.close();

  Future<bool> micPermission() async =>
      await channel.invokeMethod<bool>('micPermission') ?? false;

  Future<List<SttModel>> models() async {
    final r = await channel.invokeMethod<List<Object?>>('models');
    return [for (final m in r ?? const []) SttModel.fromMap(m as Map)];
  }

  Future<void> installModel(String id) =>
      channel.invokeMethod('installModel', {'id': id});
  Future<void> cancelInstall() => channel.invokeMethod('cancelInstall');
  Future<void> deleteModel(String id) =>
      channel.invokeMethod('deleteModel', {'id': id});

  Future<bool> recordStart() async {
    final r = await channel
        .invokeMapMethod<String, dynamic>('recordStart') ?? const {};
    if (r['ok'] != true) {
      throw StateError(r['error']?.toString() ?? 'микрофон недоступен');
    }
    return true;
  }

  /// null = слишком коротко/отменено.
  Future<Map<String, dynamic>?> recordStop() =>
      channel.invokeMapMethod<String, dynamic>('recordStop');
  Future<void> recordCancel() => channel.invokeMethod('recordCancel');
  Future<double> amplitude() async =>
      await channel.invokeMethod<double>('amplitude') ?? 0;

  Future<String> transcribe(String path, String modelId) async {
    // первый вызов включает загрузку 120-МБ модели (~15 с на медленной
    // флеш) + само распознавание — дефолтных 60 с канала не хватает
    final r = await channel
        .invokeMapMethod<String, dynamic>(
            'transcribe', {'path': path, 'modelId': modelId})
        .timeout(const Duration(minutes: 5));
    return r?['text'] as String? ?? '';
  }
}

final speechServiceProvider = Provider<SpeechService>((ref) {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
    // на тест-хостах канала нет — экран настроек покажет заглушку
    return SpeechService();
  }
  final s = SpeechService();
  ref.onDispose(s.dispose);
  return s;
});

/// Настройки диктовки (SharedPreferences; ключей нет — всё локально).
class SttSettings {
  final bool enabled;
  final String modelId;

  /// автокоррекция текста диктовки через подключённый LLM
  final bool correctWithLlm;

  /// выбор модели зафиксирован («По умолчанию»): смена возможна только
  /// после «Смена модели» — защита от случайного переключения движка
  final bool modelLocked;
  const SttSettings(
      {required this.enabled,
      required this.modelId,
      required this.correctWithLlm,
      this.modelLocked = true});

  SttSettings copyWith(
          {bool? enabled,
          String? modelId,
          bool? correctWithLlm,
          bool? modelLocked}) =>
      SttSettings(
          enabled: enabled ?? this.enabled,
          modelId: modelId ?? this.modelId,
          correctWithLlm: correctWithLlm ?? this.correctWithLlm,
          modelLocked: modelLocked ?? this.modelLocked);
}

class SttSettingsNotifier extends StateNotifier<SttSettings> {
  SttSettingsNotifier() : super(const SttSettings(
      enabled: false, modelId: 'gigaam-v3-ctc', correctWithLlm: false)) {
    loaded = _load();
  }

  /// готово ли чтение prefs — читателям (редактор) ждать этого перед read
  late final Future<void> loaded;
  static const _kEnabled = 'stt.enabled';
  static const _kModel = 'stt.model';
  static const _kCorrect = 'stt.correct_llm';
  static const _kModelLocked = 'stt.model_locked';

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  Future<void> _load() async {
    final p = await _prefs;
    state = SttSettings(
      enabled: p.getBool(_kEnabled) ?? false,
      modelId: p.getString(_kModel) ?? 'gigaam-v3-ctc',
      correctWithLlm: p.getBool(_kCorrect) ?? false,
      modelLocked: p.getBool(_kModelLocked) ?? true,
    );
  }

  Future<void> setEnabled(bool v) async {
    (await _prefs).setBool(_kEnabled, v);
    state = state.copyWith(enabled: v);
  }

  Future<void> setModel(String id) async {
    (await _prefs).setString(_kModel, id);
    state = state.copyWith(modelId: id);
  }

  Future<void> setCorrectWithLlm(bool v) async {
    (await _prefs).setBool(_kCorrect, v);
    state = state.copyWith(correctWithLlm: v);
  }

  /// «Смена модели» — разблокировать выбор; «По умолчанию» — зафиксировать
  /// выбранную модель как рабочую и снова блокировать.
  Future<void> setModelLocked(bool v) async {
    (await _prefs).setBool(_kModelLocked, v);
    state = state.copyWith(modelLocked: v);
  }
}

final sttSettingsProvider =
    StateNotifierProvider<SttSettingsNotifier, SttSettings>(
        (ref) => SttSettingsNotifier());

/// Установленная модель для диктовки: выбранная, иначе любая установленная.
Future<String?> selectedInstalledModel(
    SpeechService svc, String preferredId) async {
  try {
    final models = await svc.models();
    final chosen =
        models.where((m) => m.installed && m.id == preferredId);
    if (chosen.isNotEmpty) return chosen.first.id;
    final any = models.where((m) => m.installed);
    return any.isEmpty ? null : any.first.id;
  } catch (e) {
    AppLog.e('stt', 'models: $e');
    return null;
  }
}

/// Результат автокоррекции: текст + предупреждение, когда коррекция не
/// состоялась (связь с LLM пропала и т.п.) — диктовка не зависит от ИИ,
/// вставляется исходный текст, но человек должен видеть причину.
class DictationCorrection {
  final String text;
  final String? warning;
  const DictationCorrection(this.text, [this.warning]);
}

/// Автокоррекция диктовки через LLM (когда настроен и включён). Возвращает
/// исходный текст при любой ошибке — диктовка не должна зависеть от ИИ.
Future<DictationCorrection> correctDictation(
    String baseUrl, String apiKey, String model, String text) async {
  if (text.trim().isEmpty) return DictationCorrection(text);
  try {
    final reply = await LlmClient().send(
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
      system:
          'Ты корректируешь текст, распознанный голосовой моделью (STT), '
          'на русском. Исправь только ошибки распознавания: омофоны, '
          'разрывы слов, пунктуацию и заглавные буквы. НЕ перефразируй, '
          'не дополняй, не меняй смысл и порядок слов. Верни только '
          'исправленный текст без пояснений.',
      messages: [
        {'role': 'user', 'content': text}
      ],
    );
    final out = reply.text.trim();
    if (out.isEmpty || out.length > text.length * 3 + 80) {
      return DictationCorrection(
          text, 'ИИ-коррекция вернула пустой ответ — вставлен исходный текст');
    }
    return DictationCorrection(out);
  } on LlmError catch (e) {
    AppLog.i('stt', 'LLM-коррекция пропущена: $e');
    return DictationCorrection(text, 'ИИ-коррекция не выполнена: ${_llmHint(e)}');
  } catch (e) {
    AppLog.i('stt', 'LLM-коррекция пропущена: $e');
    return DictationCorrection(
        text, 'ИИ-коррекция не выполнена — вставлен исходный текст');
  }
}

String _llmHint(LlmError e) => switch (e.kind) {
      'offline' => 'нет связи с сервером ИИ, вставлен исходный текст',
      'timeout' => 'сервер ИИ не ответил вовремя, вставлен исходный текст',
      'auth' => 'ключ ИИ отклонён (401/403), вставлен исходный текст',
      'rate' => 'лимит запросов к ИИ (429), вставлен исходный текст',
      'server' => 'ошибка сервера ИИ (${e.status ?? ''}), вставлен исходный текст',
      _ => 'связь с ИИ потеряна, вставлен исходный текст',
    };
