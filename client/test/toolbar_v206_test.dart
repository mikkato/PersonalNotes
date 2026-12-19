// v2.0.6: контракт редизайна тулбара главной (UI/UX-рой):
// 1) замок ровно ОДИН (был дубль: шелл + AppBar списка);
// 2) фильтры папки/тегов — одно меню filters-menu вместо двух иконок,
//    дублирующих пункты rail;
// 3) вход в корзину не использует delete_outline (это строчное действие).
library;

import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/shell.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

void _ensureSqliteLib() {
  if (!Platform.isWindows) return;
  final local = File('sqlite3.dll');
  if (local.existsSync()) {
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.windows,
        () => ffi.DynamicLibrary.open(local.absolute.path));
  }
}

void main() {
  _ensureSqliteLib();
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late MkSession session;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    session = MkSession(memStore: {});
  });
  tearDown(() async => db.close());

  Future<void> bootNarrow(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const ui.Size(400 * 3, 800 * 3);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      lockedProvider.overrideWith((ref) => false),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: Scaffold(body: ShellScreen()))));
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('narrow: замок один, filters-menu есть, корзина не delete',
      (tester) async {
    await bootNarrow(tester);

    // дубль замка shell+notes_list не вернулся
    expect(find.byKey(const Key('lock-now')), findsOneWidget);
    // единое меню фильтров на месте
    expect(find.byKey(const Key('filters-menu')), findsOneWidget);
    // вход в корзину — не delete_outline (тот остаётся строчным действием
    // row-trash-*); key висит на самом IconButton
    final btn = tester.widget<IconButton>(find.byKey(const Key('trash-entry')));
    expect((btn.icon as Icon).icon, isNot(Icons.delete_outline));
    // FAB ровно один
    expect(find.byKey(const Key('new-note')), findsOneWidget);
  });

  testWidgets('filters-menu: открывается, содержит папки и теги-строку',
      (tester) async {
    await bootNarrow(tester);
    await tester.tap(find.byKey(const Key('filters-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Все папки'), findsOneWidget);
    expect(find.text('Без папки'), findsOneWidget);
    expect(find.text('Теги…'), findsOneWidget);
  });
}
