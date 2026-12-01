/// Client-side sync per PROTOCOL.md §6 — 1:1 port of pncore/sync.py SyncClient.
///
/// Transport is injected (`abstract class Transport`) — prod uses `http`
/// package (http_transport.dart, with refresh-401-retry in the app layer),
/// tests use a fake (like `transport=` in py). All methods are async in Dart.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'crypto.dart';
import 'merge.dart';
import 'ulid.dart';

class Resp {
  final int statusCode;
  final dynamic json;
  Resp(this.statusCode, [this.json]);
}

abstract class Transport {
  Future<Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query});
}

class HttpError implements Exception {
  final int statusCode;
  final dynamic body;
  HttpError(this.statusCode, this.body);
  @override
  String toString() => 'HttpError($statusCode): $body';
}

/// Транспортная ошибка (connection refused / timeout / обрыв сокета), НЕ
/// HTTP-статус-ответ — зеркало httpx.TransportError в py-порте. Transport
/// (prod HttpTransport и фейки в тестах) бросает ИМЕННО её при сетевом сбое;
/// push трактует её как network_error и штатно возвращает частичный ack.
class TransportError implements Exception {
  final Object? cause;
  TransportError([this.cause]);
  @override
  String toString() => 'TransportError: $cause';
}

/// FLUTTER_M2_DESIGN §4 (409-петля): максимум 2 итерации merge+re-PUT на item
/// за цикл push; после — оставить dirty, записать в conflicted, продолжить.
const maxPushRetries = 2;

class LocalItem {
  String id;
  String kind;
  String body; // envelope b64
  Map openMeta;
  int version; // local shadow version
  int syncedVersion; // version on server last acknowledged
  String updatedAt;
  bool dirty;

  LocalItem(this.id, this.kind, this.body, this.openMeta, this.version,
      this.syncedVersion, this.updatedAt,
      [this.dirty = false]);

  LocalItem.clone(LocalItem o)
      : id = o.id,
        kind = o.kind,
        body = o.body,
        openMeta = o.openMeta,
        version = o.version,
        syncedVersion = o.syncedVersion,
        updatedAt = o.updatedAt,
        dirty = o.dirty;
}

/// Ghost = (envelope, openMeta, version, updatedAt). `_ghost_updated` from
/// sync.py lives in the row (design §2.4 — storage-only divergence, semantics
/// identical).
class Ghost {
  String envelope;
  Map openMeta;
  int version;
  String updatedAt;
  Ghost(this.envelope, this.openMeta, this.version, this.updatedAt);
}

/// Structural (JSON) equality — mirrors Python `==` on parsed values, since
/// Dart Map/List `==` is reference equality.
bool _jsonEq(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !_jsonEq(a[k], b[k])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_jsonEq(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map || b is Map || a is List || b is List) return false;
  return a == b;
}

/// B3.1 (PERF_RELIABILITY): поключевой LWW-мердж openMeta вместо
/// `om = dict(server.openMeta)`, который тиранил локальные правки
/// (sortKey/pinned/folderId) в конфликтном окне.
///
/// Ключ есть только на одной стороне -> берём его. На обеих и значения
/// совпадают -> любое. Конфликт значения -> сторона с большим updatedAt
/// (tie -> server, как merge._lww). Ключ, удалённый ЛОКАЛЬНО и не тронутый
/// сервером (сравнительно с base), остаётся удалённым. Отсутствие ключа на
/// сервере НЕ считается удалением (порт merge_open_meta из sync.py).
/// Сравнение значений — структурное (_jsonEq), как Python `==` в pncore.
Map mergeOpenMeta(Map? base, Map? local, Map? server, String? localTs,
    String? serverTs,
    {bool fullRemote = false}) {
  final out = Map.of(base ?? const {});
  final b = base ?? const {}, l = local ?? const {}, s = server ?? const {};
  final keys = <Object>{...l.keys, ...s.keys};
  if (fullRemote) keys.addAll(b.keys.cast<Object>());
  for (final k in keys) {
    final lv = l[k], sv = s[k];
    if (!l.containsKey(k) && !s.containsKey(k)) {
      // full_remote: нет ни локально, ни на сервере (полный снимок) ->
      // удаление с обеих сторон, не переживает base.
      out.remove(k);
    } else if (!l.containsKey(k)) {
      // локально ключа нет: если сервер его не менял (== base) — это
      // локальное удаление, оно переживает; иначе сервер правит.
      if (b.containsKey(k) && _jsonEq(b[k], sv)) {
        out.remove(k);
      } else {
        out[k] = sv;
      }
    } else if (!s.containsKey(k)) {
      if (fullRemote && b.containsKey(k)) {
        // сервер (полный снимок) удалил ключ: нетронутое локально
        // удаление переживает; локальная правка поверх — лока wins.
        if (_jsonEq(lv, b[k])) {
          out.remove(k);
        } else {
          out[k] = lv;
        }
      } else {
        out[k] = lv; // сервер не прислал ключ = no-change, локальный живёт
      }
    } else if (_jsonEq(lv, sv)) {
      out[k] = lv;
    } else {
      out[k] = (localTs ?? '').compareTo(serverTs ?? '') > 0 ? lv : sv;
    }
  }
  return out;
}

class SyncClient {
  final String baseUrl;
  final String email;
  final String? password;
  String? accessToken;
  String? refreshToken;
  String? pat; // PAT mode: no sessions, no login
  final String deviceName;

  final Map<String, LocalItem> items = {};
  final Map<String, Ghost> ghosts = {};
  int cursor = 0;
  final Transport transport;
  Uint8List? _mk;

  /// B3.2 (PERF_RELIABILITY): crash-safe ghosts. ghostPersister (если задан)
  /// вызывается при КАЖДОМ изменении ghost'а; caller пишет в свою БД.
  /// Rev 1.1: ghost == null — сигнал удаления (tombstone), caller должен
  /// вычистить свою строку, иначе перезапуск resurrect'ит призрака.
  void Function(String itemId, Ghost? ghost, String updatedAt)? ghostPersister;

  /// B3.3: вызывается с новым cursor после того, как СТРАНИЦА изменений
  /// полностью применена — caller пишет cursor атомарно с items.
  /// FutureOr: caller may commit asynchronously (drift transaction); pull
  /// awaits the commit before fetching the next page.
  FutureOr<void> Function(int cursor)? onPageCommitted;

  final Map<String, (String, Map, String)> _decCache = {};

  SyncClient(this.baseUrl, this.email,
      {this.password,
      this.accessToken,
      this.refreshToken,
      this.pat,
      this.deviceName = 'pncore-dart',
      required this.transport,
      this.ghostPersister,
      this.onPageCommitted}) {
    if (password != null) {
      _mk = mkFromPassword(email, password!);
    }
  }

  Uint8List get mk {
    final m = _mk;
    if (m == null) throw StateError('no password: master key unavailable');
    return m;
  }

  /// Test/app hook: inject an already-derived MK (no Argon2 in tests).
  setMk(Uint8List v) => _mk = v;

  /// Test hook mirroring `c._dec_cache[...] = ...` in pncore py tests.
  debugSetDec(String id, String text, Map meta, String updatedAt) =>
      _decCache[id] = (text, Map.of(meta), updatedAt);

  // ---- auth / transport ----
  Map<String, String> _headers() {
    final tok = accessToken ?? pat;
    return tok == null ? {} : {'Authorization': 'Bearer $tok'};
  }

  Future<void> login() async {
    if (pat != null) return; // PAT: no sessions, no login needed
    final pw = password;
    if (pw == null) throw StateError('login requires password or pat');
    final r = await transport.request('POST', '/api/auth/login',
        jsonBody: {
          'email': email,
          'password': pw,
          'device_name': deviceName,
        });
    if (r.statusCode >= 400) throw HttpError(r.statusCode, r.json);
    final d = r.json as Map;
    accessToken = d['access'] as String;
    refreshToken = (d['refresh'] as String?) ?? refreshToken;
  }

  Future<void> refresh() async {
    final r = await transport.request('POST', '/api/auth/refresh',
        jsonBody: {'refresh': refreshToken});
    if (r.statusCode >= 400) throw HttpError(r.statusCode, r.json);
    final d = r.json as Map;
    accessToken = d['access'] as String;
    if (d['refresh'] != null) refreshToken = d['refresh'] as String;
  }

  // ---- local model ----
  LocalItem newNote(String itemId, String text, Map meta,
      [Map? openMeta]) {
    final now = nowIso();
    final body = sealNote(itemId, mk, text, meta);
    final it = LocalItem(itemId, 'note', body, openMeta ?? {}, 0, 0, now, true);
    items[itemId] = it;
    _decCache[itemId] = (text, Map.of(meta), now);
    return it;
  }

  LocalItem setNote(String itemId, String text, Map meta, [Map? openMeta]) {
    final it = items[itemId]!;
    it.body = sealNote(itemId, mk, text, meta);
    if (openMeta != null) it.openMeta = openMeta;
    it.updatedAt = nowIso();
    it.dirty = true;
    _decCache[itemId] = (text, Map.of(meta), it.updatedAt);
    return it;
  }

  (String, Map) getNote(String itemId) {
    final c = _decCache[itemId];
    if (c != null) return (c.$1, c.$2);
    final it = items[itemId]!;
    final r = unsealNote(itemId, mk, it.body);
    _decCache[itemId] = (r.text, r.meta, it.updatedAt);
    return (r.text, r.meta);
  }
  // ---- ghost storage (B3.2) ----
  void _setGhost(String itemId, String env, Map om, int ver, String updated) {
    final g = Ghost(env, om, ver, updated);
    ghosts[itemId] = g;
    ghostPersister?.call(itemId, g, updated);
  }

  // ---- push (§6) ----
  Future<Map<String, dynamic>> push() async {
    final report = <String, dynamic>{
      'pushed': <String>[],
      'merged': <String>[],
      'conflicted': <String>[],
      'network_error': false,
    };
    final pushed = report['pushed'] as List<String>;
    final merged_ = report['merged'] as List<String>;
    final conflicted = report['conflicted'] as List<String>;
    final ids = items.keys.toList()..sort();
    for (final itemId in ids) {
      final it = items[itemId]!;
      if (!it.dirty) continue;
      try {
        var payload = {
          'kind': it.kind,
          'openMeta': it.openMeta,
          'body': it.body,
        };
        Resp r;
        if (it.syncedVersion == 0) {
          // never acknowledged by server -> create via POST. (version may be
          // >0: clients bump local version on edit; the old `version == 0`
          // conjunct sent fresh-and-edited items via PUT -> eternal 404.)
          r = await transport.request('POST', '/api/items',
              headers: _headers(),
              jsonBody: {...payload, 'id': itemId});
          if (r.statusCode == 409 &&
              r.json is Map &&
              (r.json as Map)['error'] == 'exists') {
            // server has it already: If-Match=0 mismatches its version ->
            // 409 conflict with the server item -> handled by the merge loop.
            r = await transport.request('PUT', '/api/items/$itemId',
                headers: {..._headers(), 'If-Match': '0'}, jsonBody: payload);
          }
        } else {
          r = await transport.request('PUT', '/api/items/$itemId',
              headers: {..._headers(), 'If-Match': '${it.syncedVersion}'},
              jsonBody: payload);
        }
        if (r.statusCode == 200 || r.statusCode == 201) {
          _ack(itemId, r.json as Map);
          pushed.add(itemId);
          continue;
        }
        if (r.statusCode != 409) {
          throw HttpError(r.statusCode, r.json);
        }
        // 409-петля: merge+re-PUT, не более maxPushRetries итераций
        var resolved = false;
        var conflict = false;
        for (var i = 0; i < maxPushRetries; i++) {
          final server = (r.json as Map)['server'] as Map;
          // 409 answer carries the FULL server item -> deletion-aware merge
          final merged =
              await _mergeWithServer(itemId, server, fullRemote: true);
          conflict = merged.flags['textConflict'] == true;
          payload = {
            'kind': it.kind,
            'openMeta': it.openMeta,
            'body': it.body,
          };
          r = await transport.request('PUT', '/api/items/$itemId',
              headers: {..._headers(), 'If-Match': '${it.syncedVersion}'},
              jsonBody: payload);
          if (r.statusCode == 200 || r.statusCode == 201) {
            _ack(itemId, r.json as Map);
            resolved = true;
            break;
          }
          if (r.statusCode != 409) {
            throw HttpError(r.statusCode, r.json);
          }
        }
        if (!resolved) {
          // ретраи исчерпаны: оставить dirty, запомнить конфликт,
          // продолжить со следующим item (контракт §4).
          it.dirty = true;
          conflicted.add(itemId);
          continue;
        }
        (conflict ? conflicted : merged_).add(itemId);
      } catch (e) {
        // HTTP-статус (HttpError) — как раньше: летит вверх. Транспортный
        // сбой (TransportError — исключение из transport.request, не
        // HTTP-ответ): стоп, штатно вернуть частичные ack'и с
        // network_error=true (зеркало _is_network_error в py).
        if (e is! TransportError) rethrow;
        report['network_error'] = true;
        break;
      }
    }
    return report;
  }

  (String, Map) _un1(({String text, Map meta}) r) => (r.text, r.meta);

Future<MergeResult> _mergeWithServer(String itemId, Map server,
      {bool fullRemote = false}) async {
    final it = items[itemId]!;
    final g = ghosts[itemId] ?? Ghost(it.body, it.openMeta, it.syncedVersion, it.updatedAt);
    final (bText, bMeta) = _un1(
        unsealNote(itemId, mk, g.envelope));
    final (lText, lMeta) = getNote(itemId);
    final lU = _decCache[itemId]?.$3 ?? '';
    final (rText, rMeta) =
        _un1(unsealNote(itemId, mk, server['body'] as String));
    final m = merge(
      {'text': bText, 'meta': bMeta, 'updatedAt': g.updatedAt},
      {
        'text': lText,
        'meta': lMeta,
        'updatedAt': lU.isNotEmpty ? lU : it.updatedAt,
      },
      {
        'text': rText,
        'meta': rMeta,
        'updatedAt': server['updatedAt'] ?? '',
      },
    );
    final om = mergeOpenMeta(g.openMeta, it.openMeta,
        (server['openMeta'] as Map?) ?? {}, it.updatedAt,
        server['updatedAt'] as String? ?? '',
        fullRemote: fullRemote);
    setNote(itemId, m.text, m.meta, om);
    it.syncedVersion = server['version'] as int; // re-PUT If-Match on server version
    return m;
  }

  void _ack(String itemId, Map server) {
    final it = items[itemId]!;
    it.version = server['version'] as int;
    it.syncedVersion = it.version;
    it.dirty = false;
    it.openMeta = (server['openMeta'] as Map?) ?? it.openMeta;
    _setGhost(itemId, it.body, it.openMeta, it.version,
        server['updatedAt'] as String? ?? '');
  }

  // ---- pull (§6) ----
  Future<Map<String, List<String>>> pull() async {
    final report = <String, List<String>>{
      'applied': [],
      'merged': [],
      'conflicted': [],
    };
    while (true) {
      final r = await transport.request('GET', '/api/sync/changes',
          headers: _headers(),
          query: {'cursor': '$cursor', 'limit': '200'});
      if (r.statusCode >= 400) throw HttpError(r.statusCode, r.json);
      final d = r.json as Map;
      final changes = ((d['changes'] as List?) ?? const []).cast<Map>();
      if (changes.isEmpty) break;
      for (final ch in changes) {
        final s = ch['item'] as Map;
        final itemId = s['id'] as String;
        if (ch['op'] == 'delete') {
          // B5-контракт: tombstone hard-delete — убираем item из модели.
          final stale = items[itemId];
          // v1.7.9 (C4): tombstone поверх не-аканутых локальных правок —
          // раньше локальная версия удалялась, а «конфликт» был фиктивным
          // (пушить обратно было нечего). Теперь правку сохраняем: item
          // переживает tombstone как новый dirty-item (syncedVersion=0 →
          // при push создастся заново; серверный 409-merge отработает).
          if (stale != null && stale.dirty) {
            report['conflicted']!.add(itemId);
            stale.syncedVersion = 0;
            cursor = ch['seq'] as int;
            continue;
          }
          items.remove(itemId);
          final wasGhost = ghosts.remove(itemId) != null;
          _decCache.remove(itemId);
          // Rev 1.1: ghost удалён — persister обязан узнать об удалении
          // (сигнал null вместо ghost), иначе перезапуск resurrect'ит его.
          if (wasGhost || stale != null) {
            ghostPersister?.call(
                itemId, null, s['updatedAt'] as String? ?? '');
          }
          cursor = ch['seq'] as int; // B3.3: cursor двигается ПОСЛЕ применения
          continue;
        }
        var it = items[itemId];
        if (it != null && it.dirty) {
          final merged = await _mergeWithServer(itemId, s);
          // stays dirty
          if (merged.flags['textConflict'] == true) {
            report['conflicted']!.add(itemId);
          } else {
            report['merged']!.add(itemId);
          }
        } else if (it == null) {
          it = LocalItem(itemId, s['kind'] as String? ?? 'note',
              s['body'] as String, (s['openMeta'] as Map?) ?? {},
              s['version'] as int, s['version'] as int,
              s['updatedAt'] as String? ?? '');
          items[itemId] = it;
          _setGhost(itemId, it.body, it.openMeta, it.version,
              s['updatedAt'] as String? ?? '');
          _decCache.remove(itemId);
          report['applied']!.add(itemId);
        } else {
          it.body = s['body'] as String;
          it.openMeta = (s['openMeta'] as Map?) ?? {};
          it.version = it.syncedVersion = s['version'] as int;
          it.updatedAt = s['updatedAt'] as String? ?? it.updatedAt;
          _setGhost(itemId, it.body, it.openMeta, it.version,
              s['updatedAt'] as String? ?? '');
          _decCache.remove(itemId);
          report['applied']!.add(itemId);
        }
        cursor = ch['seq'] as int; // B3.3: cursor двигается ПОСЛЕ применения
      }
      // B4: consume ALL pages — уходим только когда страница неполная.
      final nxt = d['nextCursor'] as int? ?? cursor;
      if (nxt > cursor) cursor = nxt;
      onPageCommitted != null ? await onPageCommitted!(cursor) : null;
      if (changes.length < 200) break;
    }
    return report;
  }

  Future<Map<String, dynamic>> sync() async {
    final p = await push();
    final q = await pull();
    final anyDirty = items.values.any((i) => i.dirty);
    final p2 = anyDirty
        ? await push()
        : <String, dynamic>{
            'pushed': <String>[],
            'merged': <String>[],
            'conflicted': <String>[],
            'network_error': false,
          };
    return {'push': p, 'push2': p2, 'pull': q, 'cursor': cursor};
  }

  // ---- export ----
  String exportJson() {
    final out = <Map>[];
    final ids = items.keys.toList()..sort();
    for (final itemId in ids) {
      final it = items[itemId]!;
      String? text;
      Map? meta;
      try {
        final (t, m) = getNote(itemId);
        text = t;
        meta = m;
      } catch (_) {
        text = null;
        meta = null;
      }
      out.add({
        'id': itemId,
        'kind': it.kind,
        'text': text,
        'meta': meta,
        'openMeta': it.openMeta,
        'version': it.version,
        'dirty': it.dirty,
        'updatedAt': it.updatedAt,
      });
    }
    return const JsonEncoder.withIndent(' ').convert(out);
  }
}
