/// Server-less sync: one E2EE vault container on Yandex Disk — 1:1 port of
/// pncore/disk.py (disk-sync-revision.md).
///
/// File: app:PersonalNotes/PersonalNotes.pnote — bytes are ONE outer
/// XChaCha20-Poly1305 envelope (MK, AAD="pnvault/v1") over a JSON document:
///
///     {"header": {"schema": 1, "snapshotId": ULID, "prevSnapshotId": str|None,
///                 "device": str, "counter": int, "itemsCount": int,
///                 "builtAt": iso},
///      "items": [{"id","kind","openMeta","version","updatedAt","body"}],
///      "tombstones": [{"id","deletedAt","deletedBy","ttlExpiry"}]}
///
/// The ciphertext sha256 is the version marker (we do not trust Yandex ETag).
/// Yandex REST API has no CAS, so the write contract is read-before-write plus
/// a post-condition hash check with bounded retries (see DiskSyncClient.sync).
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;

import 'crypto.dart';
import 'merge.dart';
import 'ulid.dart';

final Uint8List containerAad = Uint8List.fromList(utf8.encode('pnvault/v1'));
final Uint8List magic = Uint8List.fromList(utf8.encode('PNV1'));
const int schema = 1;
const int tombstoneTtlDays = 90;
const int maxFileRetries = 2; // file-level gacha (the old maxPushRetries)

/// Транспортная ошибка (connection refused / timeout / обрыв сокета), НЕ
/// HTTP-статус-ответ — зеркало `_is_network_error` в py-порте (httpx.
/// TransportError/OSError). DiskTransport бросает ИМЕННО её при сетевом
/// сбое; sync() трактует её как {'network_error': true} (py: _is_network_error).
class TransportError implements Exception {
  final Object? cause;
  TransportError([this.cause]);
  @override
  String toString() => 'TransportError: $cause';
}

/// Local item row — py canon is the LocalItem dataclass in disk.py.
class LocalItem {
  String id;
  String kind;
  String body; // envelope b64
  Map openMeta;
  int version; // local shadow version
  int syncedVersion; // мёртвое поле wire-совместимости (сервера нет)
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

/// B3.1 (PERF_RELIABILITY): поключевой LWW-мердж openMeta — 1:1 порт
/// merge_open_meta из disk.py. Отсутствие ключа на сервере НЕ считается
/// удалением; fullRemote=true (контейнер шлёт ПОЛНЫЙ item) — отсутствие
/// ключа, бывшего в base, есть серверное удаление (нетронутое локально —
/// удаляется; изменённое локально — лока wins). Tie -> server (как merge._lww).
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

class ContainerError implements Exception {
  /// Container malformed / AEAD failed / unknown schema.
  final String message;
  ContainerError(this.message);
  @override
  String toString() => 'ContainerError: $message';
}

/// Opaque blob transport (mirror of the py duck-typed transport): get() ->
/// bytes|null; put(data); sha() -> current remote sha256 (cheap meta check;
/// may re-download). Async in Dart (like everything else here).
abstract class DiskTransport {
  Future<Uint8List?> get();
  Future<void> put(Uint8List data);
  Future<String?> sha();
}

String _sha(List<int> b) => c.sha256.convert(b).toString();

final Random _rng = Random.secure();

Uint8List _rand(int n) {
  final b = Uint8List(n);
  for (var i = 0; i < n; i++) {
    b[i] = _rng.nextInt(256);
  }
  return b;
}

// ---- container build/parse ----

Uint8List buildContainer(Map<String, LocalItem> items, Map<String, Map> tombstones,
    Uint8List mk, String device, String? prevSnapshotId, int counter,
    {int ttlDays = tombstoneTtlDays}) {
  final ids = items.keys.toList()..sort();
  final docItems = <Map<String, dynamic>>[
    for (final itemId in ids)
      {
        'id': itemId,
        'kind': items[itemId]!.kind,
        'openMeta': items[itemId]!.openMeta,
        'version': items[itemId]!.version,
        'updatedAt': items[itemId]!.updatedAt,
        'body': items[itemId]!.body,
      }
  ];
  final tIds = tombstones.keys.toList()..sort();
  final doc = <String, dynamic>{
    'header': {
      'schema': schema,
      'snapshotId': ulid(),
      'prevSnapshotId': prevSnapshotId,
      'device': device,
      'counter': counter,
      'itemsCount': docItems.length,
      'builtAt': nowIso(),
    },
    'items': docItems,
    'tombstones': [for (final k in tIds) tombstones[k]],
  };
  final pt = Uint8List.fromList(
      utf8.encode(canonicalJsonEncode(doc))); // sort_keys, compact, ensure_ascii=False
  final nonce = _rand(24);
  return Uint8List.fromList([
    ...magic,
    ...nonce,
    ...xsecretboxSeal(mk, nonce, pt, containerAad),
  ]);
}

Map<String, dynamic> parseContainer(Uint8List data, Uint8List mk) {
  if (data.length < magic.length ||
      !_bytesEq(Uint8List.sublistView(data, 0, magic.length), magic)) {
    throw ContainerError('bad magic');
  }
  final blob = Uint8List.sublistView(data, magic.length);
  if (blob.length < 24 + 16) throw ContainerError('truncated container');
  Uint8List pt;
  try {
    pt = xsecretboxOpen(
        mk, Uint8List.sublistView(blob, 0, 24), Uint8List.sublistView(blob, 24),
        containerAad);
  } catch (e) {
    throw ContainerError('container auth failed');
  }
  try {
    final doc = jsonDecode(utf8.decode(pt)) as Map<String, dynamic>;
    final header = doc['header'] as Map;
    // py: int(header["schema"]) — принимает int, numeric-строку и целый
    // double (int(1.0)==1); всё остальное -> ContainerError (fail-safe).
    final schNum = header['schema'];
    int? sch;
    if (schNum is int) {
      sch = schNum;
    } else if (schNum is double && schNum == schNum.roundToDouble()) {
      sch = schNum.round();
    } else {
      sch = int.tryParse('$schNum');
    }
    if (sch != schema) {
      // fail-safe: никогда не пишем в незнакомый контейнер
      throw ContainerError('unsupported schema $schNum');
    }
    return doc;
  } on ContainerError {
    rethrow;
  } catch (e) {
    throw ContainerError('bad container json: $e');
  }
}

bool _bytesEq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// deletedAt is "...T..Z"; ttlExpiry = deletedAt + ttl (second precision).
/// Malformed deletedAt falls back to now + ttl — exactly like py's
/// `strptime(deleted_at[:19], "%Y-%m-%dT%H:%M:%S")` except-branch: the py
/// format is STRICT (literal 'T' separator, zero-padded parts), so a
/// space-separated or short string falls back there too.
final RegExp _ttlStrictRe =
    RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$');
String _ttlIso(String deletedAt, int ttlDays) {
  int? exp;
  final head = deletedAt.length >= 19
      ? deletedAt.substring(0, 19)
      : null; // py: strptime of a <19-char string always fails -> fallback
  if (head != null && _ttlStrictRe.hasMatch(head)) {
    exp = DateTime.parse('${head}Z').toUtc().millisecondsSinceEpoch ~/ 1000 +
        ttlDays * 86400;
  } else {
    exp = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000 +
        ttlDays * 86400;
  }
  final u = DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}'
      'T${two(u.hour)}:${two(u.minute)}:${two(u.second)}Z';
}

/// Snapshot sync over an opaque byte blob (transport injected) — mirror of
/// DiskSyncClient in disk.py.
class DiskSyncClient {
  final Uint8List mk;
  final String device;
  DiskTransport transport; // mutable: tests swap in a Racer (py: c.transport = ...)

  final Map<String, LocalItem> items = {};

  /// Ghost = (envelope, openMeta, version); `_ghostUpdated` lives in a
  /// side map, exactly like py (disk.py keeps the two separate).
  final Map<String, (String, Map, int)> ghosts = {};
  final Map<String, Map> tombstones = {};
  final Map<String, String> _ghostUpdated = {};
  final Map<String, (String, Map, String)> _decCache = {};
  String? remoteBaseHash;
  String? remoteSnapshotId;

  /// Контейнер скачан, но не читается текущим MK (чужой ключ/повреждение).
  /// Пока true — push запрещён: remoteBaseHash мог и не установиться
  /// (свежее устройство), и «read-before-write» guard не сработал бы —
  /// PUT вслепую уничтожил бы чужую запись.
  bool remoteUnreadable = false;
  int counter = 0;
  bool metaDirty = false; // tombstone-изменения без dirty-items
  Map<String, dynamic>? pendingPut; // {snapshotId, sha, itemIds}
  int ttlDays = tombstoneTtlDays;
  void Function(double seconds) sleep = _noopSleep;
  void Function(String itemId, (String, Map, int)? ghost, String updatedAt)?
      ghostPersister;

  DiskSyncClient(this.mk, this.device, this.transport,
      {this.ghostPersister, void Function(double)? sleep}) {
    if (sleep != null) this.sleep = sleep;
  }

  static void _noopSleep(double s) {}

  // ---- local model ----
  LocalItem newNote(String itemId, String text, Map meta, [Map? openMeta]) {
    final now = nowIso();
    final body = sealNote(itemId, mk, text, meta);
    tombstones.remove(itemId);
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
    tombstones.remove(itemId);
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

  /// Soft delete -> tombstone inside the container (no journal).
  void deleteNote(String itemId) {
    final now = nowIso();
    _dropItem(itemId);
    tombstones[itemId] = {
      'id': itemId,
      'deletedAt': now,
      'deletedBy': device,
      'ttlExpiry': _ttlIso(now, ttlDays),
    };
    metaDirty = true;
  }

  void _dropItem(String itemId, [String updated = '']) {
    items.remove(itemId);
    final wasGhost = ghosts.remove(itemId) != null;
    _ghostUpdated.remove(itemId);
    _decCache.remove(itemId);
    // py: `item_id in self.items` is always False here (pop'd above) — kept
    // structurally 1:1 via items.containsKey after removal.
    if ((wasGhost || items.containsKey(itemId)) && ghostPersister != null) {
      ghostPersister!(itemId, null, updated);
    }
  }

  void _setGhost(String itemId, String env, Map om, int ver, String updated) {
    ghosts[itemId] = (env, om, ver);
    _ghostUpdated[itemId] = updated;
    ghostPersister?.call(itemId, (env, om, ver), updated);
  }

  // ---- merge one full remote item over a dirty local (== 409 path) ----
  MergeResult _mergeWithServer(String itemId, Map server) {
    final it = items[itemId]!;
    final g = ghosts[itemId] ?? (it.body, it.openMeta, it.syncedVersion);
    final gEnv = g.$1, gOm = g.$2;
    // g.$3 (ghost version) unused here, same as py g_ver.
    final gU = _ghostUpdated[itemId] ?? it.updatedAt;
    final b = unsealNote(itemId, mk, gEnv);
    final (lText, lMeta) = getNote(itemId);
    final lU = _decCache[itemId]?.$3 ?? '';
    final r = unsealNote(itemId, mk, server['body'] as String);
    final m = merge({
      'text': b.text,
      'meta': b.meta,
      'updatedAt': gU,
    }, {
      'text': lText,
      'meta': lMeta,
      'updatedAt': lU.isNotEmpty ? lU : it.updatedAt,
    }, {
      'text': r.text,
      'meta': r.meta,
      'updatedAt': server['updatedAt'] ?? '',
    });
    final om = mergeOpenMeta(gOm, it.openMeta,
        (server['openMeta'] as Map?) ?? const {}, it.updatedAt,
        (server['updatedAt'] as String?) ?? '',
        fullRemote: true);
    setNote(itemId, m.text, m.meta, om);
    return m;
  }

  // ---- snapshot pull ----
  void _applyRemote(Map<String, dynamic> doc, Map<String, dynamic> report) {
    final remoteIds = <String>{};
    for (final s in ((doc['items'] as List?) ?? const []).cast<Map>()) {
      final itemId = s['id'] as String;
      remoteIds.add(itemId);
      final tomb = tombstones[itemId];
      if (tomb != null) {
        // tombstone vs remote item: ТОЛЬКО строго более свежий remote edit
        // воскрешает (tie -> tombstone wins). Tie-случай «локальная
        // неаканутная правка поверх чужого удаления» живёт в ветке
        // remote-tombstone ниже (порт H4: dirty + >=).
        if (((s['updatedAt'] as String?) ?? '')
            .compareTo(tomb['deletedAt'] as String) > 0) {
          tombstones.remove(itemId);
          (report['conflicted'] as List<String>).add(itemId);
        } else {
          // удаление не старше item-версии на remote: tombstone побеждает
          // явно, item не живёт.
          tombstones[itemId] = tomb;
          _dropItem(itemId, tomb['deletedAt'] as String);
          // RE2026 deadlock-фикс: id больше НЕ живёт на remote — иначе цикл
          // по remote tombstones ниже посчитает item «resurrected upstream»,
          // пропустит удалённый remote tombstone, purge снимет наш победивший
          // tombstone по TTL, и retry-цикл pull->lost_update->pull
          // ре-применит zombie через main-ветку (it == null -> applied).
          remoteIds.remove(itemId);
          continue;
        }
      }
      final it = items[itemId];
      if (it != null && it.dirty) {
        final m = _mergeWithServer(itemId, s);
        ((m.flags['textConflict'] == true
                ? report['conflicted']
                : report['merged']) as List<String>)
            .add(itemId);
      } else if (it == null) {
        final nit = LocalItem(
            itemId,
            s['kind'] as String? ?? 'note',
            s['body'] as String,
            (s['openMeta'] as Map?) ?? {},
            s['version'] as int? ?? 0,
            0,
            (s['updatedAt'] as String?) ?? '');
        items[itemId] = nit;
        _setGhost(itemId, nit.body, nit.openMeta, nit.version,
            (s['updatedAt'] as String?) ?? '');
        _decCache.remove(itemId);
        (report['applied'] as List<String>).add(itemId);
      } else {
        it.body = s['body'] as String;
        it.openMeta = (s['openMeta'] as Map?) ?? {};
        it.version = s['version'] as int? ?? it.version;
        it.updatedAt = (s['updatedAt'] as String?) ?? it.updatedAt;
        _setGhost(
            itemId, it.body, it.openMeta, it.version, (s['updatedAt'] as String?) ?? '');
        _decCache.remove(itemId);
        (report['applied'] as List<String>).add(itemId);
      }
    }
    // remote tombstones; истёкшие (TTL) не применяем и не resurrection'им —
    // они вычищаются из контейнеров всеми узлами best-effort.
    var now = nowIso();
    for (final t in ((doc['tombstones'] as List?) ?? const []).cast<Map>()) {
      if (((t['ttlExpiry'] as String?) ?? '9999').compareTo(now) < 0) {
        tombstones.remove(t['id'] as String);
        continue;
      }
      final itemId = t['id'] as String;
      if (remoteIds.contains(itemId)) {
        continue; // resurrected upstream
      }
      final cur = tombstones[itemId];
      if (cur != null &&
          (cur['deletedAt'] as String).compareTo(t['deletedAt'] as String) >=
              0) {
        continue; // локальный tombstone свежее
      }
      final it = items[itemId];
      if (it != null &&
          it.dirty &&
          it.updatedAt.compareTo(t['deletedAt'] as String) >= 0) {
        // правка поверх удаления (порт RE2026 H4): правка живёт,
        // tombstone снимаем — при build item уйдёт как resurrection.
        // tie по мс трактуем в пользу локальной неаканутной правки.
        (report['conflicted'] as List<String>).add(itemId);
        continue;
      }
      tombstones[itemId] = Map.of(t);
      _dropItem(itemId, t['deletedAt'] as String);
    }
    // purge TTL
    now = nowIso();
    for (final k in tombstones.keys
        .where((k) => ((tombstones[k]!['ttlExpiry'] as String?) ?? '9999')
            .compareTo(now) <
        0)
        .toList()) {
      tombstones.remove(k);
    }
  }

  /// RE2026-урок: нечитаемый remote (чужая запись/битый контейнер) не должен
  /// блокировать цикл — фиксируем ошибку, push сам упрётся в sha-рассогласование
  /// и честно вернёт lost_update.
  Future<Map<String, dynamic>> _safePull() async {
    remoteUnreadable = false;
    try {
      return await snapshotPull();
    } on ContainerError catch (e) {
      remoteUnreadable = true;
      return {
        'applied': <String>[],
        'merged': <String>[],
        'conflicted': <String>[],
        'container_error': e.message,
      };
    }
  }

  Future<Map<String, dynamic>> snapshotPull() async {
    final report = <String, dynamic>{
      'applied': <String>[],
      'merged': <String>[],
      'conflicted': <String>[],
    };
    final data = await transport.get();
    if (data == null) {
      remoteBaseHash = null;
      remoteSnapshotId = null;
      return report;
    }
    final doc = parseContainer(data, mk);
    _applyRemote(doc, report);
    remoteBaseHash = _sha(data);
    remoteSnapshotId = (doc['header'] as Map)['snapshotId'] as String;
    return report;
  }

  bool _purgeExpired() {
    final now = nowIso();
    final expired = tombstones.keys
        .where((k) => ((tombstones[k]!['ttlExpiry'] as String?) ?? '9999')
            .compareTo(now) <
        0)
        .toList();
    for (final k in expired) {
      tombstones.remove(k);
      metaDirty = true;
    }
    return expired.isNotEmpty;
  }

  // ---- snapshot push ----
  Uint8List snapshotBuild() {
    _purgeExpired();
    return buildContainer(items, tombstones, mk, device, remoteSnapshotId,
        counter + 1,
        ttlDays: ttlDays);
  }

  void _ack(List<String> itemIds) {
    for (final itemId in itemIds) {
      final it = items[itemId];
      if (it == null) continue;
      it.dirty = false;
      it.syncedVersion = 0; // мёртвое поле wire-совместимости
      _setGhost(itemId, it.body, it.openMeta, it.version, it.updatedAt);
    }
    pendingPut = null;
  }

  Future<Map<String, dynamic>> snapshotPush() async {
    final report = <String, dynamic>{
      'pushed': <String>[],
      'merged': <String>[],
      'conflicted': <String>[],
      'network_error': false,
      'lost_update': false,
    };
    if (remoteUnreadable) {
      // нечитаемый чужой контейнер на Диске — не перетираем никогда
      // (на свежем устройстве remoteBaseHash ещё null, обычный guard бы
      // пропустил слепой PUT).
      report['lost_update'] = true;
      return report;
    }
    final dirty = (items.keys.toList()..sort())
        .where((i) => items[i]!.dirty)
        .toList();
    // Первичный seed: контейнера на Диске ещё нет (remoteBaseHash == null),
    // а локальные строки есть (апгрейд с сервера / выход из локального
    // режима) — dirty-флага у них нет, но первый снапшот собрать обязаны,
    // иначе локальный вольт так и не попадёт в контейнер.
    final seedPush = remoteBaseHash == null && (items.isNotEmpty || tombstones.isNotEmpty);
    if (dirty.isEmpty && !metaDirty && pendingPut == null && !seedPush) {
      return report;
    }
    if (remoteBaseHash != null) {
      // read-before-write: не пишем вслепую поверх чужой записи
      final cur = await transport.sha();
      if (cur != remoteBaseHash) {
        report['lost_update'] = true;
        return report;
      }
    }
    final snap = snapshotBuild();
    final snapSha = _sha(snap);
    final snapId = parseContainer(snap, mk)['header']['snapshotId'] as String;
    pendingPut = {'snapshotId': snapId, 'sha': snapSha, 'itemIds': dirty};
    await transport.put(snap);
    // post-condition: нас не перезаписали между GET и PUT
    if (await transport.sha() != snapSha) {
      report['lost_update'] = true;
      return report;
    }
    _ack(dirty);
    metaDirty = false;
    counter += 1;
    remoteBaseHash = snapSha;
    remoteSnapshotId = snapId;
    report['pushed'] = dirty;
    return report;
  }

  /// One file-level cycle with bounded conflict retries.
  Future<Map<String, dynamic>> sync() async {
    // crash recovery: pending PUT дожил на Диске -> просто доаквитить
    if (pendingPut != null) {
      String? cur;
      try {
        cur = await transport.sha();
      } catch (_) {
        cur = null;
      }
      if (cur == pendingPut!['sha']) {
        final ids = (pendingPut!['itemIds'] as List).cast<String>();
        _ack(ids);
        counter += 1;
        remoteBaseHash = cur;
        return {'recovered': ids, 'pull': null, 'push': null};
      }
      pendingPut = null; // нас перезаписали — обычный цикл
    }

    final report = <String, dynamic>{};
    var delay = 1.0;
    for (var attempt = 0; attempt <= maxFileRetries; attempt++) {
      String? remoteSha;
      try {
        remoteSha = await transport.sha();
      } catch (e) {
        // зеркало _is_network_error: HTTP-ответ API — не сетевой сбой
        if (e is TransportError) return {'network_error': true};
        rethrow;
      }
      if (remoteSha == remoteBaseHash &&
          !items.values.any((it) => it.dirty) &&
          !metaDirty &&
          remoteSha != null) {
        return {'idle': true};
      }
      if (remoteSha == null && items.isEmpty && tombstones.isEmpty) {
        return {'idle': true}; // пустой диск, пустой клиент
      }
      report['pull'] = await _safePull();
      report['push'] = await snapshotPush();
      if (report['push']['lost_update'] != true) {
        report['attempts'] = attempt + 1;
        return report;
      }
      if (attempt < maxFileRetries) {
        sleep(delay);
        delay = delay * 2 < 60.0 ? delay * 2 : 60.0;
      }
    }
    report['attempts'] = maxFileRetries + 1;
    return report;
  }
}
