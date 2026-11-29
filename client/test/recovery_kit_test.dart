/// Recovery Kit client tests (RECOVERY_KIT_DESIGN test-plan H flutter +~5):
/// 1. kit.dart wrapper round-trip against the shared kit_vectors.json
///    (fixture read from ../pn-core/dart/test/fixtures via dart:io).
/// 2. keycheck/hex/export helpers (golden bytes of the .pnkit from vectors).
/// 3. KitScreen: banner before generation, 12 codes rendered, checkbox gate
///    blocks continue AND back-navigation (soft-warning dialog).
/// 4. RecoverScreen: field validation (email/path/codes/words/password),
///    mode switch, single opaque error text, success -> «восстановлен».
/// 5. LoginScreen «Забыли пароль?» link opens RecoverScreen.
/// 6. ApiClient.register sends the additive kitFp field.
library;

import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/api/client.dart';
import 'package:personalnotes/crypto/kit.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/screens/kit_screen.dart';
import 'package:personalnotes/ui/screens/login_screen.dart';
import 'package:file_picker/file_picker.dart';
import 'package:personalnotes/ui/screens/recover_screen.dart';
import 'package:personalnotes/ui/screens/unlock_screen.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

void _ensureSqliteLib() {
  if (!Platform.isWindows) return;
  final local = File('sqlite3.dll');
  if (local.existsSync()) {
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.windows,
        () => ffi.DynamicLibrary.open(local.absolute.path));
  }
}

String hexOf(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List unhex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Shared interop fixture (py-generated, D5) — same file dart/py/vitest read.
File fixturesFile() =>
    File('../pn-core/dart/test/fixtures/kit_vectors.json');

List<Map<String, dynamic>> loadVectors() {
  final f = fixturesFile();
  expect(f.existsSync(), isTrue, reason: 'missing ${f.absolute.path}');
  return (jsonDecode(f.readAsStringSync())['vectors'] as List)
      .cast<Map<String, dynamic>>();
}

/// Rebuild the .pnkit file bytes from vector fields (header per Part B).
Uint8List vectorKitFile(Map<String, dynamic> v) {
  final salt = unhex(v['argonSaltHex'] as String);
  final nonce = unhex(v['nonceHex'] as String);
  final sealed = unhex(v['sealedHex'] as String);
  final header = Uint8List(68)
    ..setRange(0, 5, Uint8List.fromList([0x50, 0x4E, 0x52, 0x4B, 0x31]))
    ..[5] = 1
    ..setRange(6, 38, salt);
  header.buffer.asByteData().setUint32(38, 65536, Endian.big);
  header[42] = 3;
  header[43] = 1;
  header.setRange(44, 68, nonce);
  return Uint8List.fromList([...header, ...sealed]);
}

ClientKit fakeKit({int nCodes = 12}) => ClientKit(
      'a@example.com',
      Uint8List(32),
      const [],
      [
        for (var i = 0; i < nCodes; i++)
          '0${(i + 1).toRadixString(16).toUpperCase()}'
                  'T6R2WJ8ZC4QF0H5KM7PR9SVX1Y3BD2EG4NJ6QK8FT0A1C3V5B7D9E'
              .substring(0, 54)
      ],
      Uint8List(16),
      Uint8List.fromList([1, 2, 3]),
    );

Widget wrap(Widget w, {AppDatabase? db}) => ProviderScope(
      overrides: [
        if (db != null) databaseProvider.overrideWithValue(db),
      ],
      child: MaterialApp(home: w),
    );

/// Kit/Recover screens are tall ListViews; the default 800x600 test viewport
/// leaves the lower half unbuilt (lazy). A tall surface builds everything.
void tallViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  _ensureSqliteLib();

  // ---------- 1/2: kit.dart wrapper vs shared vectors ----------

  test('wrapper round-trip: vectors file + words -> MK (D1/D2)', () async {
    for (final v in loadVectors()) {
      final file = vectorKitFile(v);
      final mk = await restoreMkFromFile(file, v['email'] as String,
          words: (v['words'] as List).cast<String>());
      expect(hexOf(mk), v['mkHex'], reason: v['id']);
      // keycheck recomputed from MK reproduces the server kit_fp (Part D)
      expect(hexOf(kitKeycheckOf(mk, v['email'] as String)), v['keycheckHex'],
          reason: v['id']);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('wrapper: bad file -> single opaque error, no oracle', () async {
    final v = loadVectors().first;
    final file = vectorKitFile(v);
    final tampered = Uint8List.fromList(file)..[70] ^= 0xFF;
    await expectLater(
        restoreMkFromFile(tampered, v['email'] as String,
            words: (v['words'] as List).cast<String>()),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', kitRestoreError)));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('exportKitFile writes byte-exact .pnkit; kitFileName per D6',
      () async {
    final v = loadVectors().first;
    final file = vectorKitFile(v);
    final dir = Directory.systemTemp.createTempSync('pnkit-test');
    try {
      final out = await exportKitFile(file,
          fileName: 'pn-recovery-01234567.pnkit', share: false, directory: dir);
      expect(out.existsSync(), isTrue);
      expect(hexOf(await out.readAsBytes()), hexOf(file),
          reason: 'golden .pnkit bytes must survive export');
      expect(kitFileName(), matches(r'^pn-recovery-[0-9A-Z]{8}\.pnkit$'));
      expect(hexOf(unhex('deadbeef')), 'deadbeef');
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  // ---------- 3: KitScreen renders 12 codes + checkbox gate ----------

  testWidgets('KitScreen: banner, generate -> 12 codes, gate blocks exit',
      (tester) async {
    tallViewport(tester);
    ClientKit? confirmed;
    var exported = 0;
    await tester.pumpWidget(wrap(Builder(builder: (ctx) => Scaffold(
          body: Center(
            child: Builder(builder: (inner) => ElevatedButton(
                  onPressed: () => Navigator.of(inner).push(
                      MaterialPageRoute(
                          builder: (_) => KitScreen(
                                email: 'a@example.com',
                                generate: (_) async => fakeKit(),
                                exportFile: (_) async => exported++,
                                onConfirmed: (k) => confirmed = k,
                              ))),
                  child: const Text('open'),
                )),
          ),
        ))));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    // D6 warning text before generation
    expect(find.textContaining('Комплект не создан'), findsOneWidget);
    await tester.tap(find.byKey(Key('kit-generate')));
    await tester.pumpAndSettle();
    // exactly 12 codes, plus the «last chance» notice
    for (var i = 0; i < 12; i++) {
      expect(find.byKey(Key('kit-code-$i')), findsOneWidget, reason: '$i');
    }
    expect(find.text('Это последний момент, когда коды можно увидеть.'),
        findsOneWidget);
    // gate: continue disabled and back-navigation blocked until checkbox
    final btn = tester.widget<FilledButton>(find.byKey(Key('kit-continue')));
    expect(btn.onPressed, isNull);
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('kit-gate-dialog')), findsOneWidget);
    await tester.tap(find.text('Остаться'));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('kit-codes')), findsOneWidget);
    // export hits the file-export hook
    await tester.tap(find.byKey(Key('kit-export')));
    await tester.pump();
    expect(exported, 1);
    // check the gate -> continue pops with the kit
    await tester.tap(find.byKey(Key('kit-saved-gate')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key('kit-continue')));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('kit-codes')), findsNothing);
    expect(confirmed, isNotNull);
    expect(confirmed!.codes.length, 12);
  });

  // ---------- 4: RecoverScreen validation + single error + success ----------

  Future<void> pumpRecover(WidgetTester tester,
      {Uint8List Function()? restore,
      void Function()? onDone,
      Uint8List? fileBytes}) async {
    tallViewport(tester);
    await tester.pumpWidget(wrap(RecoverScreen(
      // MAJOR (UX-2): path field replaced by the system picker — inject a
      // fake that returns the given bytes (default: a tiny dummy file).
      pickFile: () async => PlatformFile(
          name: 'k.pnkit',
          size: (fileBytes ?? Uint8List(3)).length,
          bytes: fileBytes ?? Uint8List(3)),
      restore: (bytes, email, words, codes) async {
        if (restore != null) return restore();
        return Uint8List(32);
      },
      reset: (email, keycheck, password) async {},
      onMkRestored: (_) {},
      onDone: onDone ?? () {},
    )));
  }

  testWidgets('RecoverScreen: field validation errors per D6',
      (tester) async {
    await pumpRecover(tester);
    // empty submit -> email first
    await tester.tap(find.byKey(Key('recover-submit')));
    await tester.pump();
    expect(find.text('Укажите корректный email'), findsOneWidget);
    // bad email + path only
    await tester.enterText(find.byKey(Key('recover-email')), 'nope');
    await tester.tap(find.byKey(Key('recover-submit')));
    await tester.pump();
    expect(find.text('Укажите корректный email'), findsOneWidget);
    await tester.enterText(find.byKey(Key('recover-email')), 'a@b.co');
    await tester.tap(find.byKey(Key('recover-submit')));
    await tester.pump();
    expect(find.text('Выберите файл .pnkit'), findsOneWidget);
    // file picked via the picker button, <4 codes
    await tester.tap(find.byKey(Key('recover-file')));
    await tester.pump();
    await tester.enterText(find.byKey(Key('recover-code-0')), 'X');
    await tester.tap(find.byKey(Key('recover-submit')));
    await tester.pump();
    expect(find.text('Нужно минимум 4 кода'), findsOneWidget);
    // 4 codes, password too short (RegisterIn rule >=12)
    for (var i = 1; i < 4; i++) {
      await tester.enterText(find.byKey(Key('recover-code-$i')), 'X');
    }
    await tester.enterText(find.byKey(Key('recover-password')), 'short');
    await tester.tap(find.byKey(Key('recover-submit')));
    await tester.pump();
    expect(find.text('Пароль: минимум 12 символов'), findsOneWidget);
    // words mode: 32-word rule
    await tester.tap(find.byKey(Key('recover-mode')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(Key('recover-words')), 'abandon ability');
    await tester.tap(find.byKey(Key('recover-submit')));
    await tester.pump();
    expect(find.textContaining('Нужно ровно 32 слова'), findsOneWidget);
  });

  testWidgets('RecoverScreen: crypto failure -> single no-oracle text',
      (tester) async {
    await pumpRecover(tester,
        restore: () => throw StateError(kitRestoreError));
    await tester.enterText(find.byKey(Key('recover-email')), 'a@b.co');
    await tester.tap(find.byKey(Key('recover-file')));
    await tester.pump();
    for (var i = 0; i < 4; i++) {
      await tester.enterText(find.byKey(Key('recover-code-$i')), 'X');
    }
    await tester.enterText(
        find.byKey(Key('recover-password')), 'correct-horse-12');
    // real dart:io file access needs the real event loop (runAsync pattern
    // from fixes_test/ui_android_test — fake-async starves IO completions)
    await tester.runAsync(() async {
      await tester.tap(find.byKey(Key('recover-submit')));
      for (var i = 0; i < 50; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    // nonexistent path collapses to the same single formulation (D6)
    expect(find.text('не удалось восстановить: проверьте файл и коды'),
        findsOneWidget);
  });

  testWidgets('RecoverScreen: success -> «восстановлен», button to login',
      (tester) async {
    var done = 0;
    // MAJOR (UX-2): real .pnkit read replaced by picker bytes (restore is
    // faked here, content does not matter) — no dart:io round-trip needed.
    await pumpRecover(tester, onDone: () => done++, fileBytes: Uint8List(80));
    await tester.enterText(find.byKey(Key('recover-email')), 'a@b.co');
    await tester.tap(find.byKey(Key('recover-mode')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(Key('recover-words')),
        List.filled(32, 'abandon').join(' '));
    await tester.enterText(
        find.byKey(Key('recover-password')), 'correct-horse-12');
    await tester.tap(find.byKey(Key('recover-file')));
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(Key('recover-submit')));
      for (var i = 0; i < 50; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(find.text('Доступ восстановлен, старые сессии отозваны.'),
        findsOneWidget);
    await tester.tap(find.byKey(Key('recover-to-login')));
    expect(done, 1);
  });

  // ---------- 5: login link ----------

  testWidgets('LoginScreen has «Забыли пароль?» opening RecoverScreen',
      (tester) async {
    tallViewport(tester);
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await tester.pumpWidget(ProviderScope(
        overrides: [databaseProvider.overrideWithValue(db)],
        child: const MaterialApp(home: LoginScreen())));
    expect(find.byKey(Key('login-forgot-password')), findsOneWidget);
    await tester.tap(find.byKey(Key('login-forgot-password')));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('recover-submit')), findsOneWidget);
  });

  // UX-3: the unlock gate must offer the same recovery entry (no dead-end).
  testWidgets('UnlockScreen has «Забыли пароль?» opening RecoverScreen',
      (tester) async {
    tallViewport(tester);
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await tester.pumpWidget(ProviderScope(
        overrides: [databaseProvider.overrideWithValue(db)],
        child: const MaterialApp(home: UnlockScreen())));
    await tester.pump();
    expect(find.byKey(Key('unlock-forgot-password')), findsOneWidget);
    await tester.tap(find.byKey(Key('unlock-forgot-password')));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('recover-submit')), findsOneWidget);
  });

  // ---------- 6: register payload carries kitFp ----------

  test('ApiClient.register sends kitFp (additive) and omits when empty',
      () async {
    String? sent;
    final client = ApiClient(
        baseUrl: 'http://x',
        accessToken: () async => null,
        refreshToken: () async => null);
    client.dio.httpClientAdapter = _CaptureAdapter((body) => sent = body);
    await client.register(
        inviteCode: 'I',
        email: 'a@b.co',
        password: 'p' * 12,
        kitFp: 'ab' * 16);
    expect(sent, isNotNull);
    expect(jsonDecode(sent!)['kitFp'], 'ab' * 16);
    sent = null;
    await client.register(
        inviteCode: 'I', email: 'a@b.co', password: 'p' * 12);
    expect(jsonDecode(sent!).containsKey('kitFp'), isFalse);
  });
}

/// Captures the JSON Dio's transformer already encoded; answers 201 JSON.
class _CaptureAdapter implements HttpClientAdapter {
  final void Function(String body) onReq;
  _CaptureAdapter(this.onReq);

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<List<int>>? requestStream, Future<void>? cancelFuture) async {
    final d = options.data;
    onReq(d is String ? d : jsonEncode(d));
    return ResponseBody.fromString('{"access":"a","refresh":"r"}', 201,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType]
        });
  }

  @override
  void close({bool force = false}) {}
}
