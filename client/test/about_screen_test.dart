// v1.6: страница «О программе» — проверка обновления и переход к «Обновить».
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/ui/screens/about_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final channelCalls = <MethodCall>[];
  setUp(() {
    channelCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('pn/device'), (call) async {
      channelCalls.add(call);
      if (call.method == 'deviceInfo') {
        return <String, dynamic>{
          'model': 'Google Pixel Emu',
          'android': '15',
          'sdk': 35,
          'ramTotal': 8 * 1024 * 1024 * 1024,
          'ramAvail': 4 * 1024 * 1024 * 1024,
          'diskTotal': 120 * 1024 * 1024 * 1024,
          'diskFree': 60 * 1024 * 1024 * 1024,
          'appVersion': '1.5.0',
          'appBuild': 7,
          'battery': 88,
        };
      }
      if (call.method == 'openUrl') return true;
      return null;
    });
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(WidgetTester tester,
      Future<({String tag, String url})?> Function() fetch) async {
    await tester.pumpWidget(MaterialApp(
        home: AboutScreen(
            fetchLatest: fetch))); // deviceInfo грузится сам
    await settle(tester);
    // кнопка проверки под сгибом 800x600-окна — достаём скроллом
    await tester.scrollUntilVisible(
        find.byKey(const Key('about-check-update')), 200,
        scrollable: find.byType(Scrollable).first);
    await settle(tester);
  }

  testWidgets('about page shows device resources and check-update button',
      (tester) async {
    await open(tester, () async => null);
    expect(find.text('О программе'), findsOneWidget);
    expect(find.textContaining('Pixel Emu'), findsOneWidget);
    expect(find.textContaining('8192,0 МБ'), findsOneWidget);
    expect(find.byKey(const Key('about-check-update')), findsOneWidget);
  });

  testWidgets('newer release swaps the button to «Обновить» and opens URL',
      (tester) async {
    await open(tester, () async => (
          tag: 'v9.9.9',
          url: 'https://github.com/mikkato/PersonalNotes/releases/tag/v9.9.9'
        ));
    await tester.tap(find.byKey(const Key('about-check-update')));
    await settle(tester);
    expect(find.byKey(const Key('about-update-available')), findsOneWidget);
    expect(find.byKey(const Key('about-update-now')), findsOneWidget);
    await tester.tap(find.byKey(const Key('about-update-now')));
    await settle(tester);
    final call = channelCalls.last;
    expect(call.method, 'openUrl');
    expect((call.arguments as Map)['url'], contains('releases/tag/v9.9.9'));
  });

  testWidgets('same version says no updates', (tester) async {
    await open(tester, () async =>
        (tag: 'v1.5.0', url: 'https://github.com/mikkato/PersonalNotes'));
    await tester.tap(find.byKey(const Key('about-check-update')));
    await settle(tester);
    expect(find.byKey(const Key('about-check-note')), findsOneWidget);
    expect(find.textContaining('последней версии'), findsOneWidget);
    expect(find.byKey(const Key('about-update-now')), findsNothing);
  });
}
