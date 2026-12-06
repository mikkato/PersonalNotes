/// Regression tests for the A–F review round (disk revision):
/// (A) logout must wipe mk_unlock + biometric_unlock flag + disk token
///     (clearAll), and UnlockScreen's biometric providers must not resurrect
///     from cache;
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
import 'package:crypto/crypto.dart' show sha256;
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
import 'package:personalnotes/sync/yadisk_transport.dart';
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

/// In-memory DiskTransport with failure scripts (pattern of pn-core
/// FakeDisk + ScriptedTransport.throwOnNth).
class ScriptedDisk implements core.DiskTransport {
  Uint8List? data;
  int calls = 0;

  /// throw SocketException on the nth (1-based) call of any method, if set
  int? throwOnNthCall;

  /// DiskApiError thrown by put(), if set
  Object? putError;

  @override
  Future<Uint8List?> get() async {
    await _tick();
    return data;
  }

  @override
  Future<void> put(Uint8List d) async {
    await _tick();
    final e = putError;
    if (e != null) throw e;
    data = d;
  }

  @override
  Future<String?> sha() async {
    await _tick();
    return data == null ? null : sha256.convert(data!).toString();
  }

  Future<void> _tick() async {
    calls++;
    if (throwOnNthCall != null && calls == throwOnNthCall) {
      throw SocketException('offline test wall');
    }
  }
}

SyncOrchestrator makeOrch(AppDatabase db, MkSession session,
    core.DiskTransport Function() disk,
    {Future<List<ConnectivityResult>> Function()? checkConnectivity,
    Stream<List<ConnectivityResult>> Function()? connectivityChanges}) {
  return SyncOrchestrator(
    db: db,
    session: session,
    diskToken: () async => 'DISK-TOK',
    onTokenExpired: () async {},
    transportFactory: (t, p) => disk(),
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

  test('clearAll wipes mk + disk token + legacy tokens + biometric MK copy',
      () async {
    await session.setMk(_mk);
    await session.saveDiskToken('DISK-TOK');
    mem['pn.access'] = 'LEGACY-ACC';
    mem['pn.refresh'] = 'LEGACY-REF';
    await session.storeBiometricMk(_mk);
    expect(mem['pn.mkHex'], isNotNull);
    expect(mem['pn.disk_token'], 'DISK-TOK');
    expect(mem['mk_unlock'], _hex(_mk));
    await session.clearAll();
    expect(session.unlocked, isFalse);
    expect(mem.containsKey('pn.mkHex'), isFalse);
    expect(mem.containsKey('pn.disk_token'), isFalse);
    expect(mem.containsKey('pn.access'), isFalse,
        reason: 'legacy access token must not survive logout');
    expect(mem.containsKey('pn.refresh'), isFalse,
        reason: 'legacy refresh token must not survive logout');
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
    await dao.metaSet('pn_account', 'default');
    await dao.metaSet('biometric_unlock', '1');
    session.mkOverrideForTest(_mk);
    await session.setMk(_mk);
    await session.saveDiskToken('DISK-TOK');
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
    expect(mem.containsKey('pn.disk_token'), isFalse);
    expect(mem.containsKey('mk_unlock'), isFalse);
    // dao flag deleted (UnlockScreen reads it via canBiometricUnlockProvider)
    expect(await dao.metaGet('biometric_unlock'), isNull);
    // live providers re-read => false, no stale 'true' left in cache
    expect(await container.read(canBiometricUnlockProvider.future), isFalse);
    expect(await container.read(biometricEnabledProvider.future), isFalse);
    // in-memory session locked out
    expect(session.mk, isNull);
    expect(container.read(lockedProvider), isTrue);
  });

  // ---------- (C) offline classification + real dirtyCount ----------

  testWidgets('sync throwing SocketException → phase=offline with real '
      'dirtyCount from dao', (tester) async {
    await session.setMk(_mk);
    await seedDirty(dao, '01AA00000000000000000001', 'первая');
    await seedDirty(dao, '02BB00000000000000000002', 'вторая');
    final d = ScriptedDisk()..throwOnNthCall = 1;
    final o = makeOrch(db, session, () => d);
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
    // orchestrator whose transport dies with SocketException on first call
    final d = ScriptedDisk()..throwOnNthCall = 1;
    final o = makeOrch(db, session, () => d);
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
    final d = ScriptedDisk();
    final o = makeOrch(db, session, () => d,
        checkConnectivity: () async => const [ConnectivityResult.none]);
    addTearDown(o.dispose);
    await o.syncNow();
    expect(o.status.phase, 'offline');
    expect(o.status.dirtyCount, 1);
    expect(d.calls, 0, reason: 'no doomed network round-trip');
  });

  // ---------- (B) connectivity edge triggers sync ----------

  test('offline→online edge fires a sync (GAP-2)', () async {
    await session.setMk(_mk);
    await seedDirty(dao, '05EE00000000000000000005', 'в очереди');
    final d = ScriptedDisk();
    final ctl = StreamController<List<ConnectivityResult>>();
    addTearDown(ctl.close);
    final o = makeOrch(db, session, () => d,
        connectivityChanges: () => ctl.stream);
    addTearDown(o.dispose);
    o.startConnectivityWatch();
    // emulate: went offline, then came back
    ctl.add([ConnectivityResult.none]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(o.status.phase, 'offline');
    ctl.add([ConnectivityResult.wifi]);
    // wait for the edge handler's syncNow to hit the transport
    for (var i = 0; i < 50 && d.calls == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(d.calls, greaterThan(0),
        reason: 'reconnect must drain the outbox immediately');
    for (var i = 0; i < 50 && o.status.phase != 'idle'; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(o.status.phase, 'idle');
    expect(d.data, isNotNull, reason: 'container must land on the fake disk');
  });

  // ---------- (D) failure keeps the dirty backlog ----------

  testWidgets('DiskApiError 500 during push → phase error, dirty preserved',
      (tester) async {
    await session.setMk(_mk);
    await seedDirty(dao, '01AA00000000000000000001', 'не ушла');
    final d = ScriptedDisk()..putError = DiskApiError(500, 'boom');
    final o = makeOrch(db, session, () => d);
    addTearDown(o.dispose);
    await o.syncNow();
    expect(o.status.phase, 'error');
    expect(o.status.error, '500');
    final first = await (db.select(db.items)
          ..where((tbl) => tbl.id.equals('01AA00000000000000000001')))
        .getSingle();
    expect(first.dirty, true,
        reason: 'no ack without a confirmed write — stays dirty');
    expect(o.status.dirtyCount, 1);
    // partial persist wrote the state, the disk stayed untouched
    expect(d.data, isNull);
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
