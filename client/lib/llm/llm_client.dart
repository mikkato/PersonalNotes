import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../util/applog.dart';

/// Ответ /chat/completions (то, что нужно приложению).
class LlmReply {
  final String text;
  final int promptTokens;
  final int completionTokens;
  const LlmReply(this.text,
      {this.promptTokens = 0, this.completionTokens = 0});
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
/// ApiClient (refresh-токены заметочного сервера) сюда попасть не должен.
/// В AppLog — только факт вызова и тип ошибки; тело запроса (текст заметки)
/// и ключ не логируются никогда.
class LlmClient {
  final Dio _dio;
  LlmClient({Dio? dio}) : _dio = dio ?? Dio();

  Future<LlmReply> send(
      {required String baseUrl,
      required String apiKey,
      required String model,
      required List<Map<String, String>> messages,
      String? system}) async {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final body = {
      'model': model,
      'messages': [
        if (system != null && system.isNotEmpty)
          {'role': 'system', 'content': system},
        ...messages,
      ],
      'stream': false,
    };
    try {
      final r = await _dio.post<dynamic>(
        '$base/chat/completions',
        data: body,
        options: Options(
          headers: {
            'Authorization': 'Bearer $apiKey',
            'Content-Type': 'application/json',
          },
          sendTimeout: const Duration(seconds: 15),
          receiveTimeout: const Duration(seconds: 120),
          validateStatus: (s) => s != null && s < 400,
        ),
      );
      dynamic data = r.data;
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
        AppLog.i('llm', 'ответ без текста (status ${r.statusCode})');
        throw const LlmError('empty');
      }
      final usage = (json['usage'] as Map?) ?? const {};
      AppLog.i('llm',
          'ответ получен: ${content.length} симв., токены ${usage['prompt_tokens']}/${usage['completion_tokens']}');
      return LlmReply(content,
          promptTokens: (usage['prompt_tokens'] as num?)?.toInt() ?? 0,
          completionTokens: (usage['completion_tokens'] as num?)?.toInt() ?? 0);
    } on DioException catch (e) {
      throw _mapDio(e);
    } on LlmError {
      rethrow;
    } catch (e) {
      AppLog.e('llm', e);
      throw const LlmError('badjson');
    }
  }

  /// Проверка связи: GET /models; провайдеры без него — 1-токенный чат.
  Future<bool> testConnection(
      {required String baseUrl,
      required String apiKey,
      required String model}) async {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    try {
      await _dio.get<dynamic>(
        '$base/models',
        options: Options(
          headers: {'Authorization': 'Bearer $apiKey'},
          receiveTimeout: const Duration(seconds: 15),
          validateStatus: (s) => s != null && s < 400,
        ),
      );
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
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    try {
      final r = await _dio.get<dynamic>(
        '$base/models',
        options: Options(
          headers: {'Authorization': 'Bearer $apiKey'},
          receiveTimeout: const Duration(seconds: 15),
          validateStatus: (s) => s != null && s < 400,
        ),
      );
      dynamic data = r.data;
      if (data is String) {
        try {
          data = jsonDecode(data);
        } catch (_) {
          return const [];
        }
      }
      if (data is! Map) return const [];
      final items = data['data'] ?? data['models'];
      if (items is! List) return const [];
      final ids = items
          .map((e) => e is Map ? e['id'] ?? e['name'] : e)
          .whereType<String>()
          .where((s) => s.trim().isNotEmpty)
          .toList()
        ..sort();
      return ids;
    } on DioException catch (e) {
      throw _mapDio(e);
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
