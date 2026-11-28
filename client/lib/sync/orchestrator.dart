import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pncore/pncore.dart' as core;

import '../crypto/session.dart';
import '../db/dao.dart';
import '../db/database.dart';
import 'io_transport.dart';
import 'store.dart';

/// Feature flag per SPEC §2.2 / design §4: SSE is off in M2 (polling first).
const bool featureSse = false;

class SyncStatus {
  final String phase; // idle | syncing | error | offline
  final String? error;
  final int cursor;
  final int dirtyCount;
  final DateTime? lastSyncAt;
  const SyncStatus(
      {this.phase = 'idle',
      this.error,
      this.cursor = 0,
      this.dirtyCount = 0,
      this.lastSyncAt});

  SyncStatus copyWith(
          {String? phase,
          String? error,
          int? cursor,
          int? dirtyCount,
          DateTime? lastSyncAt}) =>
      SyncStatus(
          phase: phase ?? this.phase,
          error: error,
          cursor: cursor ?? this.cursor,
          dirtyCount: dirtyCount ?? this.dirtyCount,
          lastSyncAt: lastSyncAt ?? this.lastSyncAt);
}

/// Riverpod actor (design §4): one Mutex per sync cycle; syncNow = push→pull→push2
/// via pncore SyncClient on the drift-backed store.
class SyncOrchestrator {
  final AppDatabase db;
  final Dao dao;
  final DriftSyncStore store;
  final MkSession session;
  final Future<String?> Function() serverUrl;
  final Future<String?> Function() email;
  final Future<String?> Function() accessToken;
  final Future<void> Function() onTokenExpired;

  /// BLOCKER-1: rotates the refresh token when the in-memory/persisted access
  /// is missing (injectable post for tests).
  final Future<String?> Function()? rotateToken;

  /// Test seam: swap the HTTP transport (mock verifies Authorization header).
  final core.Transport Function(String baseUrl) transportFactory;

  Completer<void>? _mutex;
  bool _again = false;
  Timer? _debounce;

  final _statusCtl = StreamController<SyncStatus>.broadcast();
  Stream<SyncStatus> get statusStream => _statusCtl.stream;
  SyncStatus _status = const SyncStatus();
  SyncStatus get status => _status;

  SyncOrchestrator({
    required this.db,
    required this.session,
    required this.serverUrl,
    required this.email,
    required this.accessToken,
    required this.onTokenExpired,
    this.rotateToken,
    this.transportFactory = _defaultTransport,
  })  : dao = Dao(db),
        store = DriftSyncStore(db);

  static core.Transport _defaultTransport(String url) => IoTransport(url);

  Future<core.SyncClient?> _client() async {
    final mk = session.mk;
    final url = await serverUrl();
    final em = await email();
    if (mk == null || url == null || em == null) return null;
    // BLOCKER-1: never build a sync client without Authorization. In-memory
    // access first, then persisted access, then rotate the refresh token.
    var token = await accessToken();
    token ??= await session.accessToken();
    if (token == null && rotateToken != null) {
      token = await rotateToken!();
    }
    final c = core.SyncClient(url, em,
        pat: token, transport: transportFactory(url));
    c.setMk(mk);
    await store.hydrate(c);
    store.attach(c); // MINOR-3: per-page commit txn (cursor+items atomic)
    // outbox = dirty rows already in c.items (hydrated) — matches py push order.
    return c;
  }

  /// Debounced trigger after save (design §4a).
  void scheduleSoon() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 2), syncNow);
  }

  Future<void> syncNow() async {
    if (_mutex != null) {
      _again = true;
      return _mutex!.future;
    }
    final done = Completer<void>();
    _mutex = done;
    try {
      do {
        _again = false;
        await _runOnce();
      } while (_again);
    } finally {
      _mutex = null;
      done.complete();
    }
  }

  Future<void> _runOnce() async {
    final c = await _client();
    if (c == null) return;
    _emit(_status.copyWith(phase: 'syncing', error: null));
    try {
      final res = await c.sync();
      await store.persist(c);
      final dirty = (res['push2'] as Map?)?['conflicted'] != null
          ? (await dao.dirtyIds()).length
          : 0;
      _emit(SyncStatus(
          phase: 'idle',
          cursor: c.cursor,
          dirtyCount: dirty,
          lastSyncAt: DateTime.now()));
    } on core.HttpError catch (e) {
      if (e.statusCode == 401) {
        await onTokenExpired();
        _emit(_status.copyWith(phase: 'error', error: 'unauthorized'));
      } else {
        _emit(_status.copyWith(phase: 'error', error: '${e.statusCode}'));
      }
    } catch (e) {
      _emit(_status.copyWith(phase: 'error', error: '$e'));
    }
  }

  /// Local-only save: seal + write + mark dirty (sync fires separately).
  Future<void> saveNote(String id, String text, Map meta,
      {Map? openMeta}) async {
    final mk = session.mk;
    if (mk == null) return;
    final body = core.sealNote(id, mk, text, meta);
    final existing = await (db.select(db.items)
          ..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    final om = openMeta ??
        (existing != null ? jsonDecode(existing.openMeta) as Map : <String, dynamic>{});
    final now = core.nowIso();
    await dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: body,
      openMeta: om,
      version: (existing?.version ?? 0) + 1,
      syncedVersion: existing?.syncedVersion ?? 0,
      updatedAt: now,
      dirty: true,
      text: text,
      meta: meta,
    );
    // ghost on first edit: keep previous envelope as base if exists
    if (existing != null &&
        await (db.select(db.ghosts)..where((t) => t.id.equals(id)))
                .getSingleOrNull() ==
            null) {
      await db.into(db.ghosts).insertOnConflictUpdate(GhostsCompanion.insert(
          id: id,
          baseEnvelopeB64: existing.bodyEnvelopeB64,
          baseOpenMeta: existing.openMeta,
          baseVersion: existing.version,
          baseUpdatedAt: existing.updatedAt));
    }
    scheduleSoon();
  }

  void _emit(SyncStatus s) {
    _status = s;
    _statusCtl.add(s);
  }

  void dispose() {
    _debounce?.cancel();
    _statusCtl.close();
  }
}

/// Background entrypoint for WorkManager (design §4): runs syncNow without UI;
/// works whenever MK is available in secure storage (frozen decision §4).
/// BLOCKER-1: pulls the access token from secure storage; when missing but a
/// refresh token exists, rotates it via POST /api/auth/refresh first.
Future<void> syncNowBackground() async {
  // Guarded best-effort: no session → nothing to do.
  final session = MkSession();
  if (!await session.restore()) return;
  final db = AppDatabase.open();
  final o = SyncOrchestrator(
    db: db,
    session: session,
    serverUrl: () => Dao(db).metaGet('server_url'),
    email: () => Dao(db).metaGet('email'),
    accessToken: () => session.accessToken(),
    onTokenExpired: () async {},
    rotateToken: () async {
      final url = await Dao(db).metaGet('server_url');
      if (url == null) return null;
      return session.ensureAccessToken(url, httpPostJson);
    },
  );
  try {
    await o.syncNow();
  } finally {
    o.dispose();
    await db.close();
  }
}

Future<({int status, Map body})> httpPostJson(
    String url, Map<String, dynamic> json) async {
  final res =
      await http.post(Uri.parse(url),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode(json));
  Map body = const {};
  if (res.body.isNotEmpty) {
    try {
      body = jsonDecode(res.body) as Map;
    } catch (_) {}
  }
  return (status: res.statusCode, body: body);
}

