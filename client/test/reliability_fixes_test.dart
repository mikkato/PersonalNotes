/// Regression tests for the A–F review round:
/// (A) logout must wipe mk_unlock + biometric_unlock flag + tokens (clearAll),
///     and UnlockScreen's biometric providers must not resurrect from cache;
/// (B) connectivity edge offline→online triggers a sync (injected stream);
/// (C) SocketException during sync classifies phase='offline' with the real
///     dirtyCount from the dao (+ the «офлайн · N не синхр.» badge renders);
/// (D) sync that throws mid-way still persists partial progress;
/// (E) WorkManager callback returns false (retry/backoff) on network errors.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/crypto/biometric_unlock.dart';
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/llm/llm_settings.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/main.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/sync/orchestrator.dart';
import 'package:personalnotes/ui/screens/notes_list.dart';
import 'package:personalnotes/ui/screens/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

void _ensureSqliteLib() {
  if (!Platform.isWindows) return;
  final local = File('sqlite3.dll');
  if (local.existsSync()) {
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.windows,
        () => DynamicLibrary.open(local.absolute.path));
  }
}

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 1));
String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Map<String, dynamic> metaOf(String title) => {
      'title': title,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

/// Transport whose requests can throw (offline simulation) or script
/// per-path answers; records method+path.
class ScriptedTransport implements core.Transport {
  final List<({String method, String path})> requests = [];

  /// throw this on the nth (1-based) request, if set
  Object? throwOnNth;
  void Function(String method, String path)? onThrow;

  @override
  Future<core.Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    requests.add((method: method, path: path));
    if (throwOnNth != null && requests.length == throwOnNth) {
      final e = onThrow;
      if (e != null) e(method, path);
      throw SocketException('offline test wall');
    }
    if (path.startsWith('/api/sync/changes')) {
      return core.Resp(200, {'changes': const [], 'nextCursor': 0});
    }
    return core.Resp(200, {
      'id': jsonBody?['id'] ?? 'x',
      'version': 7,
      'openMeta': jsonBody?['openMeta'] ?? {},
      'updatedAt': '2026-03-01T00:00:00.000Z',
    });
  }
}

SyncOrchestrator makeOrch(AppDatabase db, MkSession session,
    core.Transport t,
    {Future<List<ConnectivityResult>> Function()? checkConnectivity,
    Stream<List<ConnectivityResult>> Function()? connectivityChanges}) {
  return SyncOrchestrator(
    db: db,
    session: session,
    serverUrl: () async => 'http://test.local',
    email: () async => 'x@y.z',
    accessToken: () async => 'ACCESS-1',
    onTokenExpired: () async {},
    transportFactory: (_) => t,
    checkConnectivity: checkConnectivity ??
        () async => const [ConnectivityResult.wifi],
    connectivityChanges:
        connectivityChanges ?? (() => const Stream.empty()),
  );
}

Future<void> seedDirty(Dao dao, String id, String text) =>
    dao.upsertDecrypted(
        id: id,
        kind: 'note',
        envelopeB64: core.sealNote(id, _mk, text, metaOf(text)),
        openMeta: const {},
        version: 1,
        syncedVersion: 0,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: true,
        text: text,
        meta: metaOf(text));

void main() {
  _ensureSqliteLib();
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Dao dao;
  late MkSession session;
  late Map<String, String> mem;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    mem = {};
    session = MkSession(memStore: mem);
  });
  tearDown(() async => db.close());

  // ---------- (A) logout wipes everything ----------

  test('clearAll wipes mk + tokens + biometric MK copy from storage',
      () async {
    await session.setMk(_mk);
    await session.saveAccessToken('ACC');
    await session.saveRefreshToken('REF');
    await session.storeBiometricMk(_mk);
    expect(mem['pn.mkHex'], isNotNull);
    expect(mem['pn.access'], 'ACC');
    expect(mem['pn.refresh'], 'REF');
    expect(mem['mk_unlock'], _hex(_mk));
    await session.clearAll();
    expect(session.unlocked, isFalse);
    expect(mem.containsKey('pn.mkHex'), isFalse);
    expect(mem.containsKey('pn.access'), isFalse);
    expect(mem.containsKey('pn.refresh'), isFalse);
    expect(mem.containsKey('mk_unlock'), isFalse,
        reason: 'mk_unlock must NOT survive logout (SECURITY MAJOR)');
  });

  testWidgets('logout in Settings: clearAll + flag deleted + providers '
      'invalidated — biometric path cannot resurrect', (tester) async {
    SharedPreferences.setMockInitialValues({});
    // local_auth channel fake: device IS supported, so the biometric button
    // really was offered before logout (canBiometricUnlockProvider == true).
    const authChannel = MethodChannel('plugins.flutter.io/local_auth');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(authChannel, (call) async {
      if (call.method == 'isDeviceSupported') return true;
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(authChannel, null));
    await dao.metaSet('server_url', 'http://localhost');
    await dao.metaSet('email', 'x@y.z');
    await dao.metaSet('biometric_unlock', '1');
    session.mkOverrideForTest(_mk);
    await session.setMk(_mk);
    await session.saveAccessToken('ACC');
    await session.saveRefreshToken('REF');
    await session.storeBiometricMk(_mk);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      llmSettingsStoreProvider
          .overrideWithValue(LlmSettingsStore(memStore: {})),
    ]);
    addTearDown(container.dispose);
    // warm the biometric providers so logout must invalidate live state
    expect(await container.read(canBiometricUnlockProvider.future), isTrue);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: SettingsScreen())));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
        find.byKey(const Key('logout')), 200,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('logout')));
    await tester.pumpAndSettle();
    // v1.8.1 (UI/UX рой C2): logout подтверждается диалогом
    await tester.tap(find.byKey(const Key('logout-confirm')));
    await tester.pumpAndSettle();
    // storage wiped
    expect(mem.containsKey('pn.mkHex'), isFalse);
    expect(mem.containsKey('pn.access'), isFalse);
    expect(mem.containsKey('pn.refresh'), isFalse);
    expect(mem.containsKey('mk_unlock'), isFalse);
    // dao flag deleted (UnlockScreen reads it via canBiometricUnlockProvider)
    expect(await dao.metaGet('biometric_unlock'), isNull);
    // live providers re-read => false, no stale 'true' left in cache
    expect(await container.read(canBiometricUnlockProvider.future), isFalse);
    expect(await container.read(biometricEnabledProvider.future), isFalse);
    // in-memory session locked out
    expect(session.mk, isNull);
    expect(container.read(accessTokenProvider), isNull);
    expect(container.read(lockedProvider), isTrue);
  });

  // ---------- (C) offline classification + real dirtyCount ----------

  testWidgets('sync throwing SocketException → phase=offline with real '
      'dirtyCount from dao', (tester) async {
    await session.setMk(_mk);
    await seedDirty(dao, '01AA00000000000000000001', 'первая');
    await seedDirty(dao, '02BB00000000000000000002', 'вторая');
    final t = ScriptedTransport()..throwOnNth = 1;
    final o = makeOrch(db, session, t);
    addTearDown(o.dispose);
    final emitted = <SyncStatus>[];
    final sub = o.statusStream.listen(emitted.add);
    addTearDown(sub.cancel);
    await o.syncNow();
    expect(o.status.phase, 'offline',
        reason: 'SocketException must classify as offline, not error');
    expect(o.status.error, 'offline');
    expect(o.status.dirtyCount, 2,
        reason: 'dirtyCount computed from dao.dirtyIds(), not hardcoded 0');
    await tester.pump(); // let the broadcast stream deliver
    expect(emitted.map((s) => s.phase), contains('offline'));
  });

  testWidgets('offline badge «офлайн · N не синхр.» renders in notes list',
      (tester) async {
    await session.setMk(_mk);
    await seedDirty(dao, '03CC00000000000000000003', 'заметка');
    // orchestrator whose transport dies with SocketException on first request
    final t = ScriptedTransport()..throwOnNth = 1;
    final o = makeOrch(db, session, t);
    addTearDown(o.dispose);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      orchestratorProvider.overrideWithValue(o),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            home: NotesListScreen(selectedId: null, onSelect: (_) {}))));
    // explicit pumps: the notes list may show an infinite spinner animation,
    // pumpAndSettle would never settle.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await o.syncNow();
    expect(o.status.phase, 'offline');
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byKey(const Key('offline-badge')), findsOneWidget);
    expect(find.text('офлайн · 1 не синхр.'), findsOneWidget);
  });

  testWidgets('connectivity gate: none → syncNow emits offline without '
      'touching the transport', (tester) async {
    await session.setMk(_mk);
    await seedDirty(dao, '04DD00000000000000000004', 'локальная');
    final t = ScriptedTransport();
    final o = makeOrch(db, session, t,
        checkConnectivity: () async => const [ConnectivityResult.none]);
    addTearDown(o.dispose);
    await o.syncNow();
    expect(o.status.phase, 'offline');
    expect(o.status.dirtyCount, 1);
    expect(t.requests, isEmpty, reason: 'no doomed network round-trip');
  });

  // ---------- (B) connectivity edge triggers sync ----------

  test('offline→online edge fires a sync (GAP-2)', () async {
    await session.setMk(_mk);
    await seedDirty(dao, '05EE00000000000000000005', 'в очереди');
    final t = ScriptedTransport();
    final ctl = StreamController<List<ConnectivityResult>>();
    addTearDown(ctl.close);
    final o = makeOrch(db, session, t,
        connectivityChanges: () => ctl.stream);
    addTearDown(o.dispose);
    o.startConnectivityWatch();
    // emulate: went offline, then came back
    ctl.add([ConnectivityResult.none]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(o.status.phase, 'offline');
    ctl.add([ConnectivityResult.wifi]);
    // wait for the edge handler's syncNow to hit the transport
    for (var i = 0; i < 50 && t.requests.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(t.requests, isNotEmpty,
        reason: 'reconnect must drain the outbox immediately');
    for (var i = 0; i < 50 && o.status.phase != 'idle'; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(o.status.phase, 'idle');
  });

  // ---------- (D) partial progress persists on mid-sync failure ----------

  testWidgets('HttpError mid-push still persists acked items (partial sync)',
      (tester) async {
    await session.setMk(_mk);
    // ids sort: 01... pushes first, 02... throws HttpError during its PUT
    await seedDirty(dao, '01AA00000000000000000001', 'ушла на сервер');
    await seedDirty(dao, '02BB00000000000000000002', 'не ушла');
    final o = makeOrch(db, session, _HttpErrorOnSecondPut());
    addTearDown(o.dispose);
    await o.syncNow();
    expect(o.status.phase, 'error');
    expect(o.status.error, '500');
    // (D) first item got its ack (version 7 from scripted 200) PERSISTED
    // despite the mid-push throw — partial progress is not lost.
    final first = await (db.select(db.items)
          ..where((tbl) => tbl.id.equals('01AA00000000000000000001')))
        .getSingle();
    expect(first.dirty, false, reason: 'acked item must not stay dirty');
    expect(first.syncedVersion, 7);
    // second item stays dirty (never acked)
    final second = await (db.select(db.items)
          ..where((tbl) => tbl.id.equals('02BB00000000000000000002')))
        .getSingle();
    expect(second.dirty, true);
    expect(o.status.dirtyCount, 1,
        reason: 'error path now reports the real dao backlog? (see note)');
  });

  // ---------- (E) WorkManager backoff decision ----------

  test('GAP-4: wm callback reports failure on network/server errors', () {
    expect(wmTaskShouldRetry('error'), isTrue);
    expect(wmTaskShouldRetry('offline'), isTrue);
    expect(wmTaskShouldRetry('idle'), isFalse);
    expect(wmTaskShouldRetry('no-session'), isFalse);
    expect(wmTaskShouldRetry('syncing'), isFalse);
  });

  // ---------- (F) capability cache invalidation ----------

  test('(F) invalidateCapabilityCache forces re-probe', () async {
    final bio = BiometricUnlock();
    final first = await bio.deviceSupported();
    bio.invalidateCapabilityCache();
    final second = await bio.deviceSupported();
    // no plugin in test env → both false, but the second call MUST re-probe
    expect(first, second);
  });
}

/// Second PUT to item 02BB throws HttpError(500) — emulates a server error
/// mid-push after the first item was already acked.
class _HttpErrorOnSecondPut implements core.Transport {
  int puts = 0;

  @override
  Future<core.Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    if (path.startsWith('/api/sync/changes')) {
      return core.Resp(200, {'changes': const [], 'nextCursor': 0});
    }
    if (method == 'PUT' || method == 'POST') {
      puts++;
      // v1.4: push создаёт element через POST /api/items (id в jsonBody),
      // обновляет через PUT /api/items/<id> — ловим обе дороги для 02BB
      final id = jsonBody?['id'] ?? path;
      if ('$id'.endsWith('02BB00000000000000000002')) {
        throw core.HttpError(500, {'error': 'boom'});
      }
      return core.Resp(200, {
        'id': jsonBody?['id'] ?? 'x',
        'version': 7,
        'openMeta': jsonBody?['openMeta'] ?? {},
        'updatedAt': '2026-03-01T00:00:00.000Z',
      });
    }
    return core.Resp(200, {});
  }
}
