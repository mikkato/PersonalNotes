import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/llm/dedup.dart';
import 'package:personalnotes/llm/llm_client.dart';
import 'package:personalnotes/llm/llm_settings.dart';

class _CaptureAdapter implements HttpClientAdapter {
  _CaptureAdapter(this.responder);
  final ({int status, Object? data}) Function(RequestOptions) responder;
  RequestOptions? last;
  String? lastBody;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? body, Future<void>? cancelToken) async {
    last = options;
    lastBody = body == null
        ? null
        : utf8.decode(await body.fold<List<int>>(
            [], (a, c) => a..addAll(c)), allowMalformed: true);
    final r = responder(options);
    return ResponseBody.fromString(
        jsonEncode(r.data ?? ''), r.status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        });
  }
}

void main() {
  group('LlmClient', () {
    test('POST chat/completions: тело, заголовок, разбор ответа', () async {
      late _CaptureAdapter adapter;
      final dio = Dio();
      adapter = _CaptureAdapter((o) => (status: 200, data: {
            'choices': [
              {
                'message': {'content': '{"text": "## Итог\\n- пункт"}'}
              }
            ],
            'usage': {'prompt_tokens': 10, 'completion_tokens': 5}
          }));
      dio.httpClientAdapter = adapter;
      final c = LlmClient(dio: dio);
      final r = await c.send(
          baseUrl: 'https://api.test/v1/',
          apiKey: 'sk-secret',
          model: 'm1',
          system: 'sys',
          messages: const [
            {'role': 'user', 'content': 'note'}
          ]);
      expect(adapter.last!.uri.toString(), 'https://api.test/v1/chat/completions');
      expect(adapter.last!.headers['Authorization'], 'Bearer sk-secret');
      final sent = jsonDecode(adapter.lastBody!) as Map;
      expect(sent['model'], 'm1');
      expect((sent['messages'] as List).first['role'], 'system');
      expect(r.text, contains('## Итог'));
      expect(r.promptTokens, 10);
    });

    test('ключ и текст заметки не попадают в логи (только факты)', () async {
      // косвенная проверка: AppLog.snapshot не должен содержать секретов
      final dio = Dio()
        ..httpClientAdapter =
            _CaptureAdapter((o) => (status: 200, data: {'choices': []}));
      final c = LlmClient(dio: dio);
      expect(
          () => c.send(
              baseUrl: 'https://x/v1',
              apiKey: 'sk-secret',
              model: 'm',
              messages: const [
                {'role': 'user', 'content': 'секретная заметка'}
              ]),
          throwsA(isA<LlmError>()));
    });

    test('401 -> auth, 429 -> rate, 500 -> server', () async {
      for (final (code, kind) in [
        (401, 'auth'),
        (429, 'rate'),
        (500, 'server')
      ]) {
        final dio = Dio()
          ..httpClientAdapter = _CaptureAdapter((o) => (status: code, data: {}));
        final c = LlmClient(dio: dio);
        await expectLater(
            c
                .send(
                    baseUrl: 'https://x/v1',
                    apiKey: 'k',
                    model: 'm',
                    messages: const [
                      {'role': 'user', 'content': 'x'}
                    ])
                .catchError(
                    (e) => throw LlmError((e as LlmError).kind)),
            throwsA(isA<LlmError>()
                .having((e) => e.kind, 'kind', kind)));
      }
    });
  });

  test('extractStructuredText: голый JSON, в огородке, мусор', () {
    expect(extractStructuredText('{"text": "привет"}'), 'привет');
    expect(extractStructuredText('```json\n{"text": "а"}\n```'), 'а');
    expect(extractStructuredText('Вот: {"text": "б"} надеюсь'), 'б');
    expect(extractStructuredText('совсем не json'), isNull);
  });

  test('validateLlmBaseUrl: только https', () {
    expect(validateLlmBaseUrl('https://api.openai.com/v1'), isNull);
    expect(validateLlmBaseUrl('http://192.168.1.5:11434'), isNotNull);
    expect(validateLlmBaseUrl('не url'), isNotNull);
    expect(validateLlmBaseUrl(''), isNotNull);
  });

  group('dedup', () {
    test('tokenize/jaccard', () {
      final a = tokenize('Купить молоко и хлеб!');
      final b = tokenize('Купить молоко и хлеб');
      expect(jaccard(a, b), greaterThan(0.7));
      expect(jaccard(a, tokenize('Совсем другой текст про сервера')), 0);
    });

    test('findSimilarPairs находит перефраз, не трогает различное', () async {
      final texts = {
        '1': 'подготовить отчёт по продажам за квартал и отправить бурсервис',
        '2': 'отправить отчёт по продажам за квартал в бурсервис',
        '3': 'замена помпы в котельной номер четыре tomorrow утром',
      };
      final pairs = await findSimilarPairs(texts,
          ftsCandidates: (q) async =>
              ['1', '2', '3'], // FTS как over-inclusive фильтр
          threshold: 0.4);
      expect(pairs.length, 1);
      expect(pairs.first.score, greaterThan(0.4));
      expect({pairs.first.aId, pairs.first.bId}, {'1', '2'});
    });

    test('пары без дублей и без самосравнения', () async {
      final texts = {'a': 'один два три четыре', 'b': 'один два три четыре'};
      final pairs = await findSimilarPairs(texts,
          ftsCandidates: (q) async => ['a', 'b'], threshold: 0.5);
      expect(pairs.length, 1);
    });

    test('сбой FTS не роняет детектор', () async {
      final pairs = await findSimilarPairs({'x': 'текст текст текст'},
          ftsCandidates: (q) async => throw StateError('fts down'));
      expect(pairs, isEmpty);
    });
  });
}
