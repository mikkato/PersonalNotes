// v1.6/v1.8.1: страница «О программе» — обновление полностью в приложении:
// «Проверить» → «Установить» (скачка с прогрессом) → установщик → «Перезапустить».
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/ui/screens/about_screen.dart';
import 'package:personalnotes/update/update_service.dart';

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
      if (call.method == 'restart') return true;
      return null;
    });
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(WidgetTester tester,
      Future<({String tag, String apkUrl, String? sha256})?> Function() fetch,
      {Future<String> Function(UpdateInfo, void Function(double))? downloadApk,
      Future<void> Function(String)? installer}) async {
    await tester.pumpWidget(MaterialApp(
        home: AboutScreen(
            fetchLatest: fetch,
            downloadApk: downloadApk,
            installer: installer))); // deviceInfo грузится сам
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

  testWidgets(
      'newer release -> «Установить vX»; скачка в приложении, без браузера',
      (tester) async {
    var dlCalls = 0;
    var installCalls = 0;
    await open(
        tester,
        () async => (tag: 'v9.9.9', apkUrl: 'https://example.com/app.apk', sha256: null),
        downloadApk: (info, onProgress) async {
          dlCalls++;
          expect(info.apkUrl, 'https://example.com/app.apk');
          onProgress(0.5);
          return '/tmp/update.apk';
        },
        installer: (path) async {
          installCalls++;
          expect(path, '/tmp/update.apk');
        });
    await tester.tap(find.byKey(const Key('about-check-update')));
    await settle(tester);
    expect(find.byKey(const Key('about-update-available')), findsOneWidget);
    expect(find.text('Установить v9.9.9'), findsOneWidget);
    // браузер не дёргался — обновление идёт внутри приложения
    expect(channelCalls.where((c) => c.method == 'openUrl'), isEmpty);
    await tester.tap(find.byKey(const Key('about-update-now')));
    await settle(tester);
    expect(dlCalls, 1);
    expect(installCalls, 1);
    // установщик запущен — ждём подтверждения: кнопка «Перезапустить»
    expect(find.byKey(const Key('about-restart')), findsOneWidget);
    expect(find.textContaining('подтвердите установку'), findsOneWidget);
    await tester.tap(find.byKey(const Key('about-restart')));
    await settle(tester);
    expect(channelCalls.last.method, 'restart');
  });

  testWidgets('same version says no updates', (tester) async {
    await open(tester, () async =>
        (tag: 'v1.5.0', apkUrl: 'https://example.com/app.apk', sha256: null));
    await tester.tap(find.byKey(const Key('about-check-update')));
    await settle(tester);
    expect(find.byKey(const Key('about-check-note')), findsOneWidget);
    expect(find.textContaining('последней версии'), findsOneWidget);
    expect(find.byKey(const Key('about-update-now')), findsNothing);
  });

  testWidgets('download failure shows an error, no restart button',
      (tester) async {
    await open(
        tester,
        () async => (tag: 'v9.9.9', apkUrl: 'https://example.com/app.apk', sha256: null),
        downloadApk: (i, p) async => throw Exception('SocketException'));
    await tester.tap(find.byKey(const Key('about-check-update')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('about-update-now')));
    await settle(tester);
    expect(find.textContaining('нет связи с GitHub'), findsOneWidget);
    expect(find.byKey(const Key('about-restart')), findsNothing);
  });
}
