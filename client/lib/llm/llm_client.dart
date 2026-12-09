import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../util/applog.dart';

/// Ответ /chat/completions (то, что нужно приложению).
class LlmReply {
  final String text;
  final int promptTokens;
  final int completionTokens;

  /// 'stop' | 'length' | ... — 'length' значит ответ обрезан, JSON неполный.
  final String finishReason;
  const LlmReply(this.text,
      {this.promptTokens = 0,
      this.completionTokens = 0,
      this.finishReason = ''});
}

/// Ошибки клиента — в терминах userError-слоя (текст безопасен для UI).
class LlmError implements Exception {
  final String kind; // offline|timeout|auth|rate|server|badjson|http|empty
  final int? status;
  const LlmError(this.kind, [this.status]);
  @override
  String toString() => 'LlmError($kind${status != null ? ' $status' : ''})';
}

typedef LlmSend = Future<LlmReply> Function(
    {required String baseUrl,
    required String apiKey,
    required String model,
    required List<Map<String, String>> messages});

/// OpenAI-совместимый клиент. Отдельный Dio-экземпляр: интерцептор
/// Ключ шифрования заметок (MK / refresh-токены) сюда попасть не должен.
/// В AppLog — только факт вызова и тип ошибки; тело запроса (текст заметки)
/// и ключ не логируются никогда.
class LlmClient {
  final Dio _dio;
  // v1.9.19 (по прямому указанию пользователя): проверка TLS-сертификата
  // эндпоинта ИИ ОТКЛЮЧЕНА полностью. Причина: на Huawei без GMS свежий
  // корень GlobalSign R46 отсутствует в системном хранилище — Handshake
  // рвался ещё до авторизации («валидный ключ не срабатывает»). Риск
  // перехвата трафика к своему же LiteLLM принят владельцем осознанно;
  // заметки шифруются E2EE до отправки, ключ в запросе — единственный
  // секреты этого канала.
  LlmClient({Dio? dio}) : _dio = dio ?? _insecureDio();

  static Dio _insecureDio() => Dio()
    ..httpClientAdapter = (IOHttpClientAdapter()
      ..onHttpClientCreate = (http) {
        http.badCertificateCallback = (_, __, ___) => true;
        return http;
      });

  /// Все запросы идут через основной клиент (проверка сертификата уже
  /// отключена в нём); метод оставлен как единая точка прохода запросов.
  Future<T> _withTlsFallback<T>(Future<T> Function(Dio dio) run) => run(_dio);


  /// v1.9.17: LiteLLM-подобные провайдеры отдают OpenAI-API только под
  /// /v1. Юзер вводит base как с /v1, так и без — при 404 на первом
  /// варианте повторяем со вторым (иначе «валидный ключ не срабатывает»:
  /// запрос уходит на 404-маршрут nginx, не доходя до авторизации).
  static List<String> baseCandidates(String baseUrl) {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.endsWith('/v1')) return [base, base.substring(0, base.length - 3)];
    return [base, '$base/v1'];
  }

  Future<LlmReply> send(
      {required String baseUrl,
      required String apiKey,
      required String model,
      required List<Map<String, String>> messages,
      String? system,
      int? maxTokens,
      double? temperature}) async {
    final body = {
      'model': model,
      'messages': [
        if (system != null && system.isNotEmpty)
          {'role': 'system', 'content': system},
        ...messages,
      ],
      'stream': false,
    };
    final options = Options(
      headers: {
        'Authorization': 'Bearer $apiKey',
        'Content-Type': 'application/json',
      },
      sendTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 120),
      validateStatus: (s) => s != null && s < 400,
    );
    try {
      var data = await _withTlsFallback<dynamic>((dio) async {
        for (final b in baseCandidates(baseUrl)) {
          try {
            final r = await dio.post<dynamic>('$b/chat/completions',
                data: {
                  ...body,
                  if (maxTokens != null) 'max_tokens': maxTokens,
                  if (temperature != null) 'temperature': temperature,
                },
                options: options);
            return r.data;
          } on DioException catch (e) {
            // 404 — пробуем другой префикс (/v1 vs без); остальное — наружу
            if (e.response?.statusCode == 404) continue;
            throw _mapDio(e);
          }
        }
        throw const LlmError('http', 404);
      });
      if (data is String) {
        try {
          data = jsonDecode(data);
        } catch (_) {
          throw const LlmError('badjson');
        }
      }
      if (data is! Map) throw const LlmError('badjson');
      final json = data;
      final choices = json['choices'] as List?;
      final content = choices == null || choices.isEmpty
          ? null
          : ((choices.first as Map)['message'] as Map?)?['content'];
      if (content is! String || content.trim().isEmpty) {
        AppLog.i('llm', 'ответ без текста');
        throw const LlmError('empty');
      }
      final usage = (json['usage'] as Map?) ?? const {};
      final finish = choices!.first is Map
          ? (((choices.first as Map)['finish_reason'])?.toString() ?? '')
          : '';
      AppLog.i('llm',
          'ответ получен: ${content.length} симв., токены ${usage['prompt_tokens']}/${usage['completion_tokens']}, finish=$finish');
      return LlmReply(content,
          promptTokens: (usage['prompt_tokens'] as num?)?.toInt() ?? 0,
          completionTokens: (usage['completion_tokens'] as num?)?.toInt() ?? 0,
          finishReason: finish);
    } on DioException catch (e) {
      throw _mapDio(e);
    } on LlmError {
      rethrow;
    } catch (e) {
      AppLog.e('llm', e);
      throw const LlmError('badjson');
    }
  }

  /// Максимум контекста модели: GET {base}/model/info (LiteLLM), затем
  /// /v1/models (некоторые прокси кладут context_window туда). null — если
  /// лимиты нигде не объявлены (вызывающий код использует консервативный дефолт).
  Future<({int? maxInput, int? maxOutput})> discoverContext(
      {required String baseUrl,
      required String apiKey,
      required String model}) async {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final h = Options(
        headers: {'Authorization': 'Bearer $apiKey'},
        receiveTimeout: const Duration(seconds: 15),
        validateStatus: (s) => s != null && s < 400);
    // 1) LiteLLM /model/info (base без /v1)
    for (final url in [
      '${base.endsWith('/v1') ? base.substring(0, base.length - 3) : base}/model/info',
      '$base/model/info',
    ]) {
      try {
        final r = await _dio.get<dynamic>(url, options: h);
        dynamic d = r.data;
        if (d is String) d = jsonDecode(d);
        if (d is! Map) continue;
        final data = d['data'];
        if (data is! List) continue;
        for (final entry in data) {
          if (entry is! Map) continue;
          if (entry['model_name'] != model) continue;
          final info = (entry['model_info'] as Map?) ?? entry;
          final mi = (info['max_input_tokens'] as num?)?.toInt();
          final mo = (info['max_output_tokens'] as num?)?.toInt();
          final cw = (info['context_window'] as num?)?.toInt();
          AppLog.i('llm', 'контекст $model: input=$mi output=$mo cw=$cw');
          if (mi == null && cw == null) continue;
          return (
            maxInput: mi ?? (cw != null && mo != null ? cw - mo : cw),
            maxOutput: mo
          );
        }
      } on DioException {
        continue;
      } catch (_) {
        continue;
      }
    }
    // 2) /v1/models — у некоторых прокси есть context_window
    try {
      final r = await _dio.get<dynamic>('$base/models', options: h);
      dynamic d = r.data;
      if (d is String) d = jsonDecode(d);
      if (d is Map && d['data'] is List) {
        for (final entry in (d['data'] as List)) {
          if (entry is Map && entry['id'] == model) {
            final cw = (entry['context_window'] as num?)?.toInt() ??
                (entry['max_model_len'] as num?)?.toInt();
            if (cw != null) return (maxInput: cw, maxOutput: null);
          }
        }
      }
    } catch (_) {}
    return const (maxInput: null, maxOutput: null);
  }

  /// Проверка связи: GET /models; провайдеры без него — 1-токенный чат.
  Future<bool> testConnection(
      {required String baseUrl,
      required String apiKey,
      required String model}) async {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    try {
      await _withTlsFallback((dio) => dio.get<dynamic>(
            '$base/models',
            options: Options(
              headers: {'Authorization': 'Bearer $apiKey'},
              receiveTimeout: const Duration(seconds: 15),
              validateStatus: (s) => s != null && s < 400,
            ),
          ));
      return true;
    } on DioException {
      // нет /models — пробуем минимальный чат
      try {
        await send(
            baseUrl: baseUrl,
            apiKey: apiKey,
            model: model,
            messages: const [
              {'role': 'user', 'content': '.'}
            ],
            system: 'Ответь ровно: ок');
        return true;
      } on LlmError catch (e) {
        // empty/серверные после достучавшегося запроса — связь есть
        if (e.kind == 'empty' || e.kind == 'server') return true;
        throw e;
      }
    }
  }

  /// v1.7.8: список моделей провайдера (GET /models, OpenAI-формат
  /// {data:[{id:…}]}). Пустой список — не ошибка: провайдер без /models,
  /// UI позволит ввести модель вручную.
  Future<List<String>> listModels(
      {required String baseUrl, required String apiKey}) async {
    dynamic data;
    data = await _withTlsFallback((dio) async {
      for (final base in baseCandidates(baseUrl)) {
        try {
          final r = await dio.get<dynamic>(
            '$base/models',
            options: Options(
              headers: {'Authorization': 'Bearer $apiKey'},
              receiveTimeout: const Duration(seconds: 15),
              validateStatus: (s) => s != null && s < 400,
            ),
          );
          return r.data;
        } on DioException catch (e) {
          if (e.response?.statusCode == 404) continue;
          throw _mapDio(e);
        }
      }
      throw const LlmError('http', 404); // ни один префикс не сработал
    });
    {
      if (data is String) {
        try {
          data = jsonDecode(data);
        } catch (_) {
          return const [];
        }
      }
      if (data == null || data is! Map) return const [];
      final items = data['data'] ?? data['models'];
      if (items is! List) return const [];
      final ids = items
          .map((e) => e is Map ? e['id'] ?? e['name'] : e)
          .whereType<String>()
          .where((s) => s.trim().isNotEmpty)
          .toList()
        ..sort();
      return ids;
    }
  }

  LlmError _mapDio(DioException e) {
    AppLog.i('llm', 'ошибка запроса: ${e.type.name}');
    if (e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.sendTimeout ||
        e.type == DioExceptionType.receiveTimeout) {
      return const LlmError('timeout');
    }
    if (e.type == DioExceptionType.connectionError) {
      return const LlmError('offline');
    }
    final s = e.response?.statusCode;
    if (s == 401 || s == 403) return LlmError('auth', s);
    if (s == 429) return const LlmError('rate', 429);
    if (s != null && s >= 500) return LlmError('server', s);
    return LlmError('http', s);
  }
}

/// Разбор ответа для «структурирования»: модель обязана вернуть JSON
/// {"text": "..."} — данные отдельно от инструкций (prompt-injection hygiene).
/// Терпим к огородкам ```json ... ```.
String? extractStructuredText(String raw) {
  var s = raw.trim();
  final fence = RegExp(r'^```(?:json)?\s*([\s\S]*?)\s*```$').firstMatch(s);
  if (fence != null) s = fence.group(1)!.trim();
  final start = s.indexOf('{');
  final end = s.lastIndexOf('}');
  if (start == -1 || end <= start) return null;
  try {
    final j = jsonDecode(s.substring(start, end + 1));
    if (j is Map && j['text'] is String) return j['text'] as String;
  } catch (_) {}
  return null;
}
