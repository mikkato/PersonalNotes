import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart' show DioException, DioExceptionType;
import 'package:pncore/pncore.dart' as core;

import '../crypto/session.dart';
import '../db/dao.dart';
import '../db/database.dart';
import '../export/archive.dart';
import '../util/applog.dart';
import 'counting_transport.dart';
import 'store.dart';
import 'yadisk_transport.dart';

/// Riverpod actor (design §4): one Mutex per sync cycle; the whole vault is
/// ONE E2EE container on Yandex Disk — DiskSyncClient (pncore) does
/// snapshot pull → merge → snapshot push over the injected DiskTransport.
class SyncStatus {
  /// v1.8.0: фаза 'local' — синхронизация выключена режимом
  /// «Хранить локально» (см. SyncOrchestrator.localOnly).
  final String phase; // idle | syncing | error | offline | local
  final String? error;

  /// counter: порядковый номер последнего записанного снапшота контейнера
  final int cursor;
  final int dirtyCount;

  /// Defensive read of the pncore report's 'conflicted' list.
  final int conflictedCount;
  final DateTime? lastSyncAt;

  /// v1.2 ФИЧА 4: байты последнего цикла (up/down) по контейнеру.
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

/// Meta keys (SyncMeta) — sync-state moved off the server into local meta.
const String kMetaAccount = 'pn_account'; // stable MK key (NOT an email)
const String kMetaDiskPath = 'disk_file'; // Yandex Disk path of container
const String kDiskFileDefault = 'app:/PersonalNotes.pnote';

class SyncOrchestrator {
  final AppDatabase db;
  final Dao dao;
  final DiskDriftStore store;
  final MkSession session;

  /// OAuth-токен Яндекс.Диска: secure storage 'pn.disk_token' (providers
  /// wires it), injectable for tests.
  final Future<String?> Function() diskToken;

  /// Стабильный meta-ключ вывода MK ('pn_account', default 'default').
  final Future<String> Function() account;

  /// Путь контейнера на Диске (meta 'disk_file', default app:.../pnote).
  final Future<String> Function() diskPath;

  /// 401/403 от Диска (OAuth умер) — вызывающий слой обязан отдать лок /
  /// переавторизацию диска-токена.
  final Future<void> Function() onTokenExpired;

  /// Test seam: swap the disk transport (fake in-memory blob, DiskTransport
  /// contract like FakeDisk in pn-core/dart/test/disk_test.dart).
  final core.DiskTransport Function(String token, String path) transportFactory;

  Completer<void>? _mutex;
  bool _again = false;
  Timer? _debounce;

  /// S6: bounded deferred retries after lost_update (диск изменился под
  /// нами). Без лимита пара вечно пишущих устройств гоняла бы бесконечный
  /// цикл sync→lost_update→sync, упираясь в rate-limit Яндекса.
  int _lostRetries = 0;
  Timer? _lostRetryTimer;

  /// v1.2 ФИЧА 4: счётчик байт текущего цикла (пересоздаётся в _client()).
  CountingDiskTransport? _counting;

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
    required this.diskToken,
    required this.onTokenExpired,
    Future<String> Function()? account,
    Future<String> Function()? diskPath,
    this.transportFactory = _defaultTransport,
    Future<bool> Function()? localOnly,
    Future<List<ConnectivityResult>> Function()? checkConnectivity,
    Stream<List<ConnectivityResult>> Function()? connectivityChanges,
  })  : dao = Dao(db),
        store = DiskDriftStore(db),
        account = account ??
            (() async =>
                await Dao(db).metaGet(kMetaAccount) ?? 'default'),
        diskPath = diskPath ??
            (() async =>
                await Dao(db).metaGet(kMetaDiskPath) ?? kDiskFileDefault),
        localOnly = localOnly ?? (() async => false),
        checkConnectivity = checkConnectivity ??
            (() => Connectivity().checkConnectivity()),
        connectivityChanges =
            connectivityChanges ?? (() => Connectivity().onConnectivityChanged),
        // The gate is only meaningful where the plugin actually answers:
        // injected seams (tests) or Android. On other hosts the platform
        // channel can hang forever and fake-async never runs the real 2s
        // timeout — skip the gate entirely there.
        _connGateActive = checkConnectivity != null || Platform.isAndroid;

  final bool _connGateActive;

  static core.DiskTransport _defaultTransport(String token, String path) =>
      YandexDiskTransport(token: token, path: path);

  Future<core.DiskSyncClient?> _client() async {
    final mk = session.mk;
    if (mk == null) return null;
    final token = await diskToken();
    if (token == null || token.isEmpty) return null; // не настроен диск
    final counting = CountingDiskTransport(
        transportFactory(token, await diskPath()));
    _counting = counting;
    final device = await dao.metaGet('device_name') ?? 'android';
    final c = core.DiskSyncClient(mk, device, counting);
    await store.hydrate(c);
    store.attach(c);
    // outbox = dirty rows already in c.items (hydrated)
    return c;
  }

  /// Debounced trigger after save (design §4a).
  void scheduleSoon() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 2), syncNow);
  }

  Future<void> syncNow() async {
    // v1.8.0 «Хранить локально»: режим выбран при стартовой настройке —
    // синхронизация выключена полностью, ни один байт заметок не уходит
    // наружу. Статус отдаём локальный, чтобы статус-бар не врал.
    if (await localOnly()) {
      _emit(_status.copyWith(
          phase: 'local',
          error: null,
          dirtyCount: (await dao.dirtyIds()).length));
      return;
    }
    // Диск не настроен (токена нет) — молчаливый no-op раньше оставлял
    // статус-бар врущим («синхронизировано»). Теперь честная пометка:
    // донесём до юзера «диск не настроен» (настройка токена — Настройки →
    // Яндекс.Диск).
    final tok = await diskToken();
    if (tok == null || tok.isEmpty) {
      AppLog.i('sync', 'диск не настроен — токена нет (secure storage пуст)');
      _emit(_status.copyWith(
          phase: 'idle',
          error: 'disk_not_configured',
          dirtyCount: (await dao.dirtyIds()).length));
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
      // DiskSyncClient reports network trouble in-band (mirror of the old
      // push() behaviour) — never assume a key exists.
      final netErr = res['network_error'] == true;
      final dirty = (await dao.dirtyIds()).length;
      if (netErr) {
        _emit(_status.copyWith(
            phase: 'offline', error: 'offline', dirtyCount: dirty));
        return;
      }
      // GAP-3: dirtyCount is ALWAYS the truth from the dao, not a guess.
      final conflicted = _reportConflicted(res);
      final rep = res['push'];
      final pull = res['pull'];
      if (pull is Map && pull['container_error'] != null) {
        // Чужой/битый контейнер на Диске (другой MK, повреждение): локальная
        // база не тронута, pncore не пишет поверх нечитаемого (guard в
        // snapshotPush). Пользователь видит внятную ошибку, а не «тихий idle».
        AppLog.i('sync',
            'контейнер на Диске не читается текущим ключом: ${pull['container_error']}');
        _emit(_status.copyWith(
            phase: 'error',
            error: 'foreign_container',
            dirtyCount: dirty,
            conflictedCount: conflicted));
        return;
      }
      if (rep is Map && rep['lost_update'] == true) {
        // нас перезаписали между GET и PUT после всех ретраев — отложить:
        // следующий цикл начнётся с pull чужого снапшота (merge сам разберётся)
        AppLog.i('sync',
            'lost_update — диск изменился под нами, цикл отложен до след. триггера');
        _emit(SyncStatus(
            phase: 'idle',
            error: 'lost_update',
            dirtyCount: dirty,
            conflictedCount: conflicted,
            lastSyncAt: _status.lastSyncAt));
        // S6: ограниченный отложенный retry (2 попытки с удвоением паузы) —
        // юзер не обязан тыкать «Синхронизировать» руками, и вечной петли
        // при конкурентном писателе не возникает. Дальше спасают ресум
        // приложения, pull-to-refresh и WorkManager (15 мин).
        if (_lostRetries < 2) {
          _lostRetries++;
          final delaySec = _lostRetries == 1 ? 5 : 15;
          AppLog.i('sync',
              'отложенный повтор синка №$_lostRetries через ${delaySec}с');
          _lostRetryTimer?.cancel();
          _lostRetryTimer = Timer(Duration(seconds: delaySec), syncNow);
        }
        return;
      }
      AppLog.i('sync',
          'ок: снапшот #${c.counter}, dirty $dirty, конфликтов $conflicted'
          '${rep is Map ? ', pushed ${(rep['pushed'] as List?)?.length ?? 0}/merged ${(rep['merged'] as List?)?.length ?? 0}' : ''}'
          '${pull is Map ? ', получено ${(pull['applied'] as List?)?.length ?? 0}' : ''}'
          '${res['idle'] == true ? ' · пусто' : ''}'
          ' · байты ↑${_counting?.up ?? 0} ↓${_counting?.down ?? 0}');
      _emit(SyncStatus(
          phase: 'idle',
          cursor: c.counter,
          dirtyCount: dirty,
          conflictedCount: conflicted,
          lastSyncAt: DateTime.now(),
          bytesUp: _counting?.up ?? 0,
          bytesDown: _counting?.down ?? 0));
    } on DiskAuthError {
      // OAuth-токен Диска протух/отозван (401/403) — частичный прогресс
      // модели сохраняем, затем лок/переавторизация диска-токена.
      await _persistPartial(c);
      final dirty = (await dao.dirtyIds()).length;
      AppLog.i('sync', 'диск: OAuth отвергнут (401/403) — требую переавторизацию');
      await onTokenExpired();
      _emit(_status.copyWith(
          phase: 'error', error: 'unauthorized', dirtyCount: dirty));
    } catch (e) {
      await _persistPartial(c);
      final dirty = (await dao.dirtyIds()).length;
      // GAP-3: transport-level failures (no route / connection reset / DNS)
      // classify as offline, with the real dirty backlog from the dao.
      if (_isOfflineError(e)) {
        AppLog.i('sync', 'сбой сети ($e) — оффлайн-статус');
        _emit(_status.copyWith(
            phase: 'offline', error: 'offline', dirtyCount: dirty));
      } else if (e is DiskApiError) {
        AppLog.i('sync', 'диск HTTP ${e.statusCode}: ${e.message}');
        _emit(_status.copyWith(
            phase: 'error', error: '${e.statusCode}', dirtyCount: dirty));
      } else {
        AppLog.e('sync', 'неизвестный сбой синка: $e',
            StackTrace.current);
        _emit(_status.copyWith(phase: 'error', error: '$e', dirtyCount: dirty));
      }
    }
  }

  /// (D) Best-effort persist of whatever the client model already merged
  /// when a sync phase threw mid-way (items + ghosts + counter survive).
  Future<void> _persistPartial(core.DiskSyncClient c) async {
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
    if (e is core.TransportError) return true;
    if (e is DioException) {
      return e.type == DioExceptionType.connectionError ||
          e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout;
    }
    // disk transport (dart:io HttpClient) surfaces the raw errors below.
    final s = e.toString();
    return s.contains('SocketException') ||
        s.contains('Failed host lookup') ||
        s.contains('Connection refused');
  }

  static int _reportConflicted(Map res) {
    var n = 0;
    for (final k in const ['pull', 'push']) {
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
        final connected = results.any((r) => r != ConnectivityResult.none);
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

  /// Disk revision: окончательное удаление из корзины → TOMBSTONE в
  /// контейнере, чтобы удаление разошлось по другим устройствам. Ядро
  /// (DiskSyncClient.deleteNote) пишет tombstone в свою модель; здесь мы
  /// пишем его напрямую в meta 'pn.tombstones' (тот же формат, hydrate()
  /// поднимет его в следующую модель) и удаляем локальные строки.
  Future<void> purgeLocal(List<String> ids) async {
    if (ids.isEmpty) return;
    final now = core.nowIso();
    final exp = DateTime.now()
        .toUtc()
        .add(const Duration(days: 90))
        .toIso8601String()
        .split('.')
        .first
        .replaceAll('+00:00', 'Z');
    Map<String, Map> tombs = {};
    try {
      final raw = await dao.metaGet('pn.tombstones');
      if (raw != null) {
        for (final t in (jsonDecode(raw) as List).cast<Map>()) {
          tombs[t['id'] as String] = Map.of(t);
        }
      }
    } catch (_) {
      tombs = {};
    }
    for (final id in ids) {
      tombs[id] = {
        'id': id,
        'deletedAt': now,
        'deletedBy': await dao.metaGet('device_name') ?? 'android',
        'ttlExpiry': exp,
      };
    }
    await dao.metaSet('pn.tombstones', jsonEncode(tombs.values.toList()));
    // v1.9.3: tombstone без meta_dirty не доезжал до Диска — idle-проверка
    // ядра гасила push («нет dirty-строк»), и удалённое воскресало при
    // следующей чистой установке/другом устройстве.
    await dao.metaSet('pn.meta_dirty', '1');
    await dao.deleteItems(ids);
    scheduleSoon();
  }

  /// Local-only save: seal + write + mark dirty (sync fires separately).
  /// v1.7 ПРИORITET-1: если существующий конверт НЕ открывается текущим MK,
  /// запись отклоняется — иначе слепой перезапечат placeholder'ом затрёт
  /// реальный контент (локально и в контейнере на Диске). Читаемая base
  /// проверяется до seal.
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
        (existing != null
            ? jsonDecode(existing.openMeta) as Map
            : <String, dynamic>{});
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
  /// записи что saveNote: envelope + openMeta + dirty=true → sync унесёт в
  /// контейнер на Диск. Неизвестный kind или text==null (note без текста) —
  /// пропуск. Возвращает (импортировано, новых, обновлено, пропущено).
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
      // перезапечат уничтожил бы единственный локальный шифртекст. Такую
      // строку пропускаем (тот же гейт, что в saveNote): сначала
      // «Расшифровать», потом импорт.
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
    _lostRetryTimer?.cancel();
    _connSub?.cancel();
    _statusCtl.close();
  }
}

/// Background entrypoint for WorkManager (design §4): runs syncNow without UI;
/// works whenever MK + disk token are available in secure storage (frozen
/// decision §4).
///
/// GAP-4 seam: returns the resulting SyncStatus phase so the WorkManager
/// callback can report failure (network/disk errors → Android backs off)
/// instead of blindly reporting success. 'no-session' when nothing to do.
Future<String> syncNowBackgroundStatus() async {
  // v1.9.14: фоновый isolate без перехватчиков — любое вылетевшее
  // исключение роняло всё приложение (падение «на синхронизации»).
  // Ловим всё, ложим в logcat/журнал, отдаём фазу ошибки наружу.
  try {
    // Guarded best-effort: no session → nothing to do.
    final session = MkSession();
    if (!await session.restore()) return 'no-session';
    final db = AppDatabase.open();
    final o = SyncOrchestrator(
      db: db,
      session: session,
      diskToken: () => session.diskToken(),
      onTokenExpired: () async {},
      // v1.8.0: фоновый WorkManager-sync тоже обязан уважать локальный режим
      localOnly: () async => await Dao(db).metaGet('local_only') == '1',
    );
    try {
      await o.syncNow();
      return o.status.phase;
    } finally {
      o.dispose();
      await db.close();
    }
  } catch (e, st) {
    // ignore: avoid_print
    print('PN sync-bg FATAL: $e\n$st');
    return 'error: $e';
  }
}

Future<void> syncNowBackground() async {
  await syncNowBackgroundStatus();
}
