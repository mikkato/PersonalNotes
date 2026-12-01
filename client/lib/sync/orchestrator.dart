import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart' show DioException, DioExceptionType;
import 'package:http/http.dart' as http;
import 'package:pncore/pncore.dart' as core;

import '../crypto/session.dart';
import '../db/dao.dart';
import '../db/database.dart';
import '../export/archive.dart';
import '../util/applog.dart';
import 'counting_transport.dart';
import 'io_transport.dart';
import 'store.dart';

/// Feature flag per SPEC §2.2 / design §4: SSE is off in M2 (polling first).
const bool featureSse = false;

class SyncStatus {
  /// v1.8.0: фаза 'local' — синхронизация выключена режимом
  /// «Хранить локально» (см. SyncOrchestrator.localOnly).
  final String phase; // idle | syncing | error | offline | local
  final String? error;
  final int cursor;
  final int dirtyCount;

  /// Defensive read of the pncore report's 'conflicted' list (parallel
  /// pncore change: push() never throws on 2nd-409, it reports here).
  final int conflictedCount;
  final DateTime? lastSyncAt;

  /// v1.2 ФИЧА 4: байты канонического JSON последнего цикла (up/down).
  final int bytesUp;
  final int bytesDown;
  const SyncStatus(
      {this.phase = 'idle',
      this.error,
      this.cursor = 0,
      this.dirtyCount = 0,
      this.conflictedCount = 0,
      this.lastSyncAt,
      this.bytesUp = 0,
      this.bytesDown = 0});

  SyncStatus copyWith(
          {String? phase,
          String? error,
          int? cursor,
          int? dirtyCount,
          int? conflictedCount,
          DateTime? lastSyncAt,
          int? bytesUp,
          int? bytesDown}) =>
      SyncStatus(
          phase: phase ?? this.phase,
          error: error,
          cursor: cursor ?? this.cursor,
          dirtyCount: dirtyCount ?? this.dirtyCount,
          conflictedCount: conflictedCount ?? this.conflictedCount,
          lastSyncAt: lastSyncAt ?? this.lastSyncAt,
          bytesUp: bytesUp ?? this.bytesUp,
          bytesDown: bytesDown ?? this.bytesDown);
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

  /// v1.3: access-токен получил 401 — вызывающий слой обязан выбросить его
  /// из своей памяти (StateProvider), иначе ensureAccessToken вернёт труп
  /// как `current` и refresh никогда не спросится.
  final void Function()? onAccessStale;

  /// BLOCKER-1: rotates the refresh token when the in-memory/persisted access
  /// is missing (injectable post for tests).
  final Future<String?> Function()? rotateToken;

  /// Test seam: swap the HTTP transport (mock verifies Authorization header).
  final core.Transport Function(String baseUrl) transportFactory;

  Completer<void>? _mutex;
  bool _again = false;
  Timer? _debounce;

  /// v1.2 ФИЧА 4: счётчик байт текущего цикла (пересоздаётся в _client()).
  CountingTransport? _counting;

  /// v1.3: один ретрай с ротацией refresh на цикл syncNow() при 401.
  bool? _retriedAfter401;

  /// GAP-2: connectivity stream subscription + last-known connectivity edge.
  StreamSubscription<List<ConnectivityResult>>? _connSub;
  bool _wasConnected = true;

  /// Test seams (defaults hit the real connectivity_plus plugin; the plugin
  /// is a singleton we cannot subclass, so we inject plain functions).
  final Future<List<ConnectivityResult>> Function() checkConnectivity;
  final Stream<List<ConnectivityResult>> Function() connectivityChanges;

  /// v1.8.0 «Хранить локально»: когда true, синхронизация полностью
  /// выключена — заметки не покидают устройство (данные никуда не уходят,
  /// phase='local' виден в статус-баре).
  final Future<bool> Function() localOnly;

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
    this.onAccessStale,
    this.rotateToken,
    this.transportFactory = _defaultTransport,
    Future<bool> Function()? localOnly,
    Future<List<ConnectivityResult>> Function()? checkConnectivity,
    Stream<List<ConnectivityResult>> Function()? connectivityChanges,
  })  : dao = Dao(db),
        store = DriftSyncStore(db),
        localOnly = localOnly ?? (() async => false),
        checkConnectivity = checkConnectivity ??
            (() => Connectivity().checkConnectivity()),
        connectivityChanges =
            connectivityChanges ?? (() => Connectivity().onConnectivityChanged),
        // The gate is only meaningful where the plugin actually answers:
        // injected seams (tests) or Android. On other hosts the platform
        // channel can hang forever and fake-async never runs the real 2s
        // timeout — skip the gate entirely there.
        _connGateActive =
            checkConnectivity != null || Platform.isAndroid;

  final bool _connGateActive;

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
    // v1.2 ФИЧА 4: каждый цикл получает свой CountingTransport (bytesUp/
    // bytesDown = байты ПОСЛЕДНЕГО цикла; CountingTransport.totalUp/Down —
    // накопитель сессии, читается прямо из класса в UI).
    final counting = CountingTransport(transportFactory(url));
    _counting = counting;
    final c =
        core.SyncClient(url, em, pat: token, transport: counting);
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
    _retriedAfter401 = false; // v1.3: один ретрай refresh на цикл
    // v1.8.0 «Хранить локально»: режим выбран при стартовой настройке —
    // синхронизация выключена полностью, ни один байт заметок не уходит
    // наружу. Статус отдаём локальный, чтобы статус-бар не врал.
    if (await localOnly()) {
      _emit(_status.copyWith(
          phase: 'local', error: null, dirtyCount: (await dao.dirtyIds()).length));
      return;
    }
    // GAP-2: cheap offline gate — skip a doomed round-trip when the OS says
    // there is no connectivity at all (badge the UI instead). Best-effort:
    // plugin missing/errors (desktop/tests) => fall through and try anyway.
    try {
      if (_connGateActive) {
        // Hard timeout: an unresponsive plugin (test hosts, exotic ROMs) must
        // never wedge syncNow — treat "no answer" as "try anyway".
        final results = await checkConnectivity().timeout(
            const Duration(seconds: 2),
            onTimeout: () => [ConnectivityResult.wifi]);
        final connected = results.any((r) => r != ConnectivityResult.none);
        _wasConnected = connected;
        if (!connected) {
          _emit(_status.copyWith(
              phase: 'offline',
              error: 'offline',
              dirtyCount: (await dao.dirtyIds()).length));
          return;
        }
      }
    } catch (_) {}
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
      // GAP-2/pn-core defensive: newer pncore push() never throws on network
      // errors but reports them; older versions report 'conflicted' per-phase.
      // Read both shapes with fallbacks (never assume a key exists).
      final netErr = _reportNetworkError(res);
      if (netErr) {
        _emit(_status.copyWith(
            phase: 'offline',
            error: 'offline',
            cursor: c.cursor,
            dirtyCount: (await dao.dirtyIds()).length));
        return;
      }
      // GAP-3: dirtyCount is ALWAYS the truth from the dao, not a guess.
      // Defensive read of report['conflicted'] (new pncore never throws on
      // 2nd-409): conflicted rows stay dirty, so they surface via dirtyCount
      // AND via the additive conflictedCount for status display.
      final conflicted = _reportConflicted(res);
      final dirty = (await dao.dirtyIds()).length;
      final rep = res is Map ? res['push'] : null;
      final pull = res is Map ? res['pull'] : null;
      AppLog.i('sync',
          'ок: курсор ${c.cursor}, dirty $dirty, конфликтов $conflicted'
          '${rep is Map ? ', pushed ${(rep['pushed'] as List?)?.length ?? 0}/merged ${(rep['merged'] as List?)?.length ?? 0}' : ''}'
          '${pull is Map ? ', получено ${(pull['applied'] as List?)?.length ?? pull['count'] ?? 0}' : ''}'
          ' · байты ↑${_counting?.up ?? 0} ↓${_counting?.down ?? 0}');
      _emit(SyncStatus(
          phase: 'idle',
          cursor: c.cursor,
          dirtyCount: dirty,
          conflictedCount: conflicted,
          lastSyncAt: DateTime.now(),
          bytesUp: _counting?.up ?? 0,
          bytesDown: _counting?.down ?? 0));
    } on core.HttpError catch (e) {
      // (D) push/pull mutate `c` in place before throwing (acked items,
      // merged conflicts, per-page pull) — persist that partial progress.
      await _persistPartial(c);
      // GAP-3: dirtyCount always computed from the dao, even on error.
      final dirty = (await dao.dirtyIds()).length;
      if (e.statusCode == 401) {
        // v1.3: access-токен протух — это НОРМАЛЬНО (TTL 15 мин). Сначала
        // тихая ротация refresh + один ретрай; лок только если refresh тоже
        // отвергнут (тогда честное «сессия истекла»).
        AppLog.i('sync', 'HTTP 401 — пробую ротацию refresh-токена');
        try {
          await session.invalidateAccessToken();
        } catch (_) {}
        onAccessStale?.call();
        _retriedAfter401 ??= false;
        if (!_retriedAfter401! && rotateToken != null) {
          _retriedAfter401 = true;
          final t = await rotateToken!();
          if (t != null) {
            AppLog.i('sync', 'refresh принят — повторяю цикл синка');
            await _runOnce();
            return;
          }
        }
        AppLog.i('sync', 'refresh отвергнут — требую разблокировку');
        await onTokenExpired();
        _emit(_status.copyWith(
            phase: 'error', error: 'unauthorized', dirtyCount: dirty));
      } else {
        _emit(_status.copyWith(
            phase: 'error', error: '${e.statusCode}', dirtyCount: dirty));
      }
    } catch (e) {
      await _persistPartial(c);
      final dirty = (await dao.dirtyIds()).length;
      // GAP-3: transport-level failures (no route / connection reset / DNS)
      // classify as offline, with the real dirty backlog from the dao.
      if (_isOfflineError(e)) {
        _emit(_status.copyWith(
            phase: 'offline', error: 'offline', dirtyCount: dirty));
      } else {
        _emit(_status.copyWith(phase: 'error', error: '$e', dirtyCount: dirty));
      }
    }
  }

  /// (D) Best-effort persist of whatever the client model already merged
  /// when a sync phase threw mid-way (cursor + acked/merged items survive).
  Future<void> _persistPartial(core.SyncClient c) async {
    try {
      await store.persist(c);
    } catch (_) {
      // partial persist must never mask the original error
    }
  }

  static bool _isOfflineError(Object e) {
    if (e is SocketException) return true;
    if (e is HttpException) return true;
    if (e is TimeoutException) return true;
    if (e is DioException) {
      return e.type == DioExceptionType.connectionError ||
          e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout;
    }
    // pncore transport (dart:io HttpClient) surfaces the raw errors below.
    final s = e.toString();
    return s.contains('SocketException') ||
        s.contains('Failed host lookup') ||
        s.contains('Connection refused');
  }

  static bool _reportNetworkError(Map res) {
    for (final k in const ['push', 'push2', 'pull']) {
      final r = res[k];
      if (r is Map && r['network_error'] == true) return true;
    }
    return res['network_error'] == true;
  }

  static int _reportConflicted(Map res) {
    var n = 0;
    for (final k in const ['push', 'push2', 'pull']) {
      final r = res[k];
      if (r is Map) n += (r['conflicted'] as List?)?.length ?? 0;
    }
    return n;
  }

  /// GAP-2: start watching connectivity. On transition to a connected
  /// network (with a dirty backlog to drain) triggers a sync; on loss of
  /// connectivity emits phase='offline' immediately (before a doomed sync).
  Future<void> startConnectivityWatch() async {
    _connSub?.cancel();
    // Plugin presence probe: on hosts without connectivity_plus (widget
    // tests on desktop, web), checkConnectivity throws MissingPluginException
    // — catch it HERE and stay unwatched. Without this gate the failed
    // EventChannel activation is reported through FlutterError.onError and
    // fails unrelated widget tests.
    try {
      // Hard timeout: on some test hosts the platform channel never answers
      // (not even MissingPluginException) — an unbounded await wedges every
      // widget test that builds the provider scope.
      await checkConnectivity().timeout(const Duration(seconds: 2));
    } catch (_) {
      return;
    }
    try {
      _connSub = connectivityChanges().listen((results) async {
        final connected =
            results.any((r) => r != ConnectivityResult.none);
        if (connected && !_wasConnected) {
          // offline -> online edge: drain the outbox now instead of waiting
          // for the next poll/WorkManager window.
          if ((await dao.dirtyIds()).isNotEmpty) {
            syncNow();
          } else {
            scheduleSoon();
          }
        } else if (!connected && _wasConnected) {
          // online -> offline edge: badge the UI with the real backlog.
          _emit(_status.copyWith(
              phase: 'offline',
              error: 'offline',
              dirtyCount: (await dao.dirtyIds()).length));
        }
        _wasConnected = connected;
      }, onError: (_) {
        // plugin vanished mid-session (tests/desktop): stay quiet, syncNow
        // gate + error classification still emit phase 'offline'.
      });
    } catch (_) {
      // stream unavailable — syncNow gate + classification still cover it.
    }
  }

  /// Local-only save: seal + write + mark dirty (sync fires separately).
  /// v1.7 ПРИORITET-1: если существующий конверт НЕ открываетcя текущим MK,
  /// запись отклоняется — иначе слепой перезапечат placeholder'ом затрёт
  /// реальный контент (локально и на сервере). Читаемоеbase проверяется до seal.
  Future<void> saveNote(String id, String text, Map meta,
      {Map? openMeta}) async {
    final mk = session.mk;
    if (mk == null) return;
    final existing = await (db.select(db.items
          )..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    if (existing != null && existing.kind == 'note') {
      try {
        core.unsealNote(id, mk, existing.bodyEnvelopeB64);
      } catch (_) {
        AppLog.i('sync',
            'saveNote ОТКЛОНЕНА $id: существующий конверт не расшифровывается '
                'текущим ключом — запись перезаписала бы реальные данные');
        throw StateError('undecryptable');
      }
    }
    final body = core.sealNote(id, mk, text, meta);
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

  /// v1.2 ФИЧА 6: импорт записей из JSON-снимка (parseSnapshot). Тот же путь
  /// записи что saveNote: envelope + openMeta + dirty=true → sync унесёт на
  /// сервер. Неизвестный kind или text==null (note без текста) — пропуск.
  /// Возвращает (импортировано, новых, обновлено, пропущено).
  Future<({int imported, int added, int updated, int skipped})>
      importRecords(List<ExportRecord> records) async {
    final mk = session.mk;
    if (mk == null) {
      throw StateError('нужна разблокировка (MK)');
    }
    var added = 0, updated = 0, skipped = 0;
    for (final r in records) {
      final existing = await (db.select(db.items)
            ..where((t) => t.id.equals(r.id)))
          .getSingleOrNull();
      // v1.7.9 (I1): существующий конверт не читается текущим MK — слепой
      // перезапечат уничтожил бы единственный локальный шифртекст, а PUT
      // увяз в 409-merge на нечитаемом base. Такую строку пропускаем
      // (тот же гейт, что в saveNote): сначала «Расшифровать», потом импорт.
      if (existing != null) {
        try {
          if (r.kind == 'note') {
            core.unsealNote(r.id, mk, existing.bodyEnvelopeB64);
          } else {
            core.unsealTagFolder(r.id, mk, existing.bodyEnvelopeB64);
          }
        } catch (_) {
          AppLog.i('sync',
              'import пропускает ${r.id}: локальный конверт не читается текущим ключом');
          skipped++;
          continue;
        }
      }
      String env;
      Map meta;
      String text;
      if (r.kind == 'note') {
        if (r.text == null || r.meta == null) {
          skipped++;
          continue;
        }
        meta = Map.from(r.meta!);
        text = r.text!;
        env = core.sealNote(r.id, mk, text, meta);
      } else if (r.kind == 'tag' || r.kind == 'folder') {
        meta = {
          if (r.meta != null) ...Map.from(r.meta!),
          'name': r.name ?? '',
          'index': r.index ?? 0,
        };
        text = '';
        env = core.sealTagFolder(r.id, mk,
            {'name': r.name ?? '', 'index': r.index ?? 0}, meta);
      } else {
        skipped++;
        continue;
      }
      await dao.upsertDecrypted(
        id: r.id,
        kind: r.kind,
        envelopeB64: env,
        openMeta: Map.from(r.openMeta),
        version: (existing?.version ?? 0) + 1,
        syncedVersion: existing?.syncedVersion ?? 0,
        updatedAt: core.nowIso(),
        dirty: true,
        text: text,
        meta: meta,
      );
      existing == null ? added++ : updated++;
    }
    if (added + updated > 0) scheduleSoon();
    return (
      imported: added + updated,
      added: added,
      updated: updated,
      skipped: skipped
    );
  }

  void _emit(SyncStatus s) {
    // v1.2 ФИЧА 4: любой emit несёт байты текущего цикла (0 если транспорт
    // ещё не строился — например connectivity-gate до _client()).
    // ПОЛНАЯ реконструкция, не copyWith: copyWith штатно затирает error.
    s = SyncStatus(
        phase: s.phase,
        error: s.error,
        cursor: s.cursor,
        dirtyCount: s.dirtyCount,
        conflictedCount: s.conflictedCount,
        lastSyncAt: s.lastSyncAt,
        bytesUp: _counting?.up ?? 0,
        bytesDown: _counting?.down ?? 0);
    _status = s;
    _statusCtl.add(s);
  }

  void dispose() {
    _debounce?.cancel();
    _connSub?.cancel();
    _statusCtl.close();
  }
}

/// Background entrypoint for WorkManager (design §4): runs syncNow without UI;
/// works whenever MK is available in secure storage (frozen decision §4).
/// BLOCKER-1: pulls the access token from secure storage; when missing but a
/// refresh token exists, rotates it via POST /api/auth/refresh first.
///
/// GAP-4 seam: returns the resulting SyncStatus phase so the WorkManager
/// callback can report failure (network/server errors → Android backs off)
/// instead of blindly reporting success. 'no-session' when nothing to do.
Future<String> syncNowBackgroundStatus() async {
  // Guarded best-effort: no session → nothing to do.
  final session = MkSession();
  if (!await session.restore()) return 'no-session';
  final db = AppDatabase.open();
  final o = SyncOrchestrator(
    db: db,
    session: session,
    serverUrl: () => Dao(db).metaGet('server_url'),
    email: () => Dao(db).metaGet('email'),
    accessToken: () => session.accessToken(),
    onTokenExpired: () async {},
    // v1.8.0: фоновый WorkManager-sync тоже обязан уважать локальный режим
    localOnly: () async => await Dao(db).metaGet('local_only') == '1',
    rotateToken: () async {
      final url = await Dao(db).metaGet('server_url');
      if (url == null) return null;
      return session.ensureAccessToken(url, httpPostJson);
    },
  );
  try {
    await o.syncNow();
    return o.status.phase;
  } finally {
    o.dispose();
    await db.close();
  }
}

Future<void> syncNowBackground() async {
  await syncNowBackgroundStatus();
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

