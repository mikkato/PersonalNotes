// v1.7.8: селектор модели, заполняемый после «Проверить»; «ОК» закрыт
// до успешной проверки связи.
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/llm/llm_client.dart';
import 'package:personalnotes/llm/llm_settings.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/screens/llm_endpoint_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubAdapter implements HttpClientAdapter {
  _StubAdapter(this.status, this.body);
  final int status;
  final Map<String, dynamic> body;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<List<int>>? requestStream, Future<void>? cancelFuture) async {
    return ResponseBody.fromString(jsonEncode(body), status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('listModels: OpenAI-формат data[].id, пустые id отбрасываются, '
      'сортировка', () async {
    final dio = Dio()
      ..httpClientAdapter = _StubAdapter(200, {
        'object': 'list',
        'data': [
          {'id': 'z-model', 'object': 'model'},
          {'id': 'a-model', 'object': 'model'},
          {'name': 'no-id-but-name'},
          {'id': ''},
        ]
      });
    final models = await LlmClient(dio: dio)
        .listModels(baseUrl: 'https://x/v1', apiKey: 'k');
    expect(models, ['a-model', 'no-id-but-name', 'z-model']);
  });

  test('listModels: ответ без data — пустой список, не ошибка', () async {
    final dio = Dio()..httpClientAdapter = _StubAdapter(200, {'foo': 1});
    expect(
        await LlmClient(dio: dio)
            .listModels(baseUrl: 'https://x/v1', apiKey: 'k'),
        isEmpty);
  });

  testWidgets('до «Проверить»: ОК задизейблен, подсказка про список',
      (t) async {
    t.view.physicalSize = const Size(1200, 2600);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.resetPhysicalSize);
    SharedPreferences.setMockInitialValues({});
    final store = LlmSettingsStore(memStore: {});
    await t.pumpWidget(ProviderScope(
      overrides: [llmSettingsStoreProvider.overrideWithValue(store)],
      child: const MaterialApp(home: LlmEndpointScreen()),
    ));
    await t.pumpAndSettle();

    final ok = t.widget<FilledButton>(find.byKey(const Key('llm-ok')));
    expect(ok.onPressed, isNull, reason: 'ОК закрыт до проверки связи');
    expect(find.textContaining('появится список'), findsOneWidget);
    expect(find.byKey(const Key('llm-model')), findsOneWidget);
    // поле модели до проверки — обычный ввод, не селектор
    expect(find.byType(DropdownButtonFormField<String>), findsNothing);
  });
}
