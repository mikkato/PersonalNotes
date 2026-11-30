// v1.7.6: несохранённый ввод на странице эндпоинта переживает гибель стека
// (после блокировки возврат ведёт на UnlockScreen, страница пересоздаётся).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/llm/llm_settings.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/screens/llm_endpoint_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late LlmSettingsStore store;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store = LlmSettingsStore(memStore: {}); // FLUTTER_TEST → мем-стор
  });

  Widget app() => ProviderScope(
        overrides: [llmSettingsStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(home: LlmEndpointScreen()),
      );

  Future<void> type(WidgetTester tester, Key k, String text) async {
    await tester.enterText(find.byKey(k), text);
    await tester.pump(const Duration(milliseconds: 500)); // дебаунс
  }

  testWidgets('введённые URL/модель/ключ сохраняются в черновик', (t) async {
    await t.pumpWidget(app());
    await type(t, const Key('llm-url'), 'https://api.example.com/v1');
    await type(t, const Key('llm-model'), 'qwen3.8-flash-next');
    await type(t, const Key('llm-key'), 'sk-secret');
    final d = await store.loadDraft();
    expect(d.baseUrl, 'https://api.example.com/v1');
    expect(d.model, 'qwen3.8-flash-next');
    expect(d.hasKey, isTrue);
    expect(await store.draftApiKey(), 'sk-secret');
    // ключ не должен попасть в prefs под каким-либо ключом
    final sp = await SharedPreferences.getInstance();
    for (final k in sp.getKeys()) {
      expect(sp.getString(k), isNot(contains('sk-secret')));
    }
  });

  testWidgets('новая страница поднимает черновик (гибель стека)', (t) async {
    await store.saveDraft(baseUrl: 'https://a.example/v1', model: 'm1');
    await store.saveDraftKey('sk-keep');
    await t.pumpWidget(app());
    await t.pumpAndSettle();
    expect(find.text('https://a.example/v1'), findsOneWidget);
    expect(find.text('m1'), findsOneWidget);
    // ключ — в masked-поле: проверяем содержимое контроллера через длинный
    // поле-маркер: число точек = длина
    final field = t.widget<TextField>(find.byKey(const Key('llm-key')));
    expect(field.controller!.text, 'sk-keep');
  });

  test('wipe() стирает и черновик ключа', () async {
    await store.saveDraftKey('sk-x');
    await store.wipe();
    expect(await store.draftApiKey(), isNull);
  });
}
