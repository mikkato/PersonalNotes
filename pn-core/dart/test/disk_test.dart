/// Tests for server-less snapshot sync (pncore.disk) against a FakeDisk —
/// 1:1 mirror of pncore py test_disk.py.
///
/// FakeDisk = вменяемый удалённый blob: get/put/sha; опционально симуляция
/// конкурентной записи (put другой стороны между нашими GET и PUT).
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;
import 'package:pncore/pncore.dart';
import 'package:test/test.dart';

final Uint8List mk = mkFromPassword('u@test.dev', 'password-1234');

Uint8List _shaBytes(List<int> b) => Uint8List.fromList(c.sha256.convert(b).bytes);

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

class FakeDisk implements DiskTransport {
  Uint8List? data;

  @override
  Future<Uint8List?> get() async => data;

  @override
  Future<void> put(Uint8List d) async {
    data = d;
  }

  @override
  Future<String?> sha() async => data == null ? null : _hex(_shaBytes(data!));
}

DiskSyncClient _client(DiskTransport disk, [String device = 'devA']) =>
    DiskSyncClient(mk, device, disk, sleep: (_) {});

final Random _rng = Random.secure();
Uint8List _rand(int n) {
  final b = Uint8List(n);
  for (var i = 0; i < n; i++) {
    b[i] = _rng.nextInt(256);
  }
  return b;
}

void main() {
  test('container roundtrip and tamper', () async {
    final c = _client(FakeDisk());
    c.newNote('01A', 'раз', {'title': 't', 'tags': ['x']});
    final blob = c.snapshotBuild();
    final doc = parseContainer(blob, mk);
    expect((doc['header'] as Map)['schema'], 1);
    expect((doc['header'] as Map)['itemsCount'], 1);
    // auth fail
    final tampered = Uint8List.fromList(
        [...blob.sublist(0, blob.length - 4), ...Uint8List(4)]);
    expect(() => parseContainer(tampered, mk), throwsA(isA<ContainerError>()));
    // bad magic
    final badMagic = Uint8List.fromList([
      ...utf8.encode('XXXX'),
      ...blob.sublist(4),
    ]);
    expect(() => parseContainer(badMagic, mk), throwsA(isA<ContainerError>()));
  });

  test('first push then second client pulls', () async {
    final disk = FakeDisk();
    final a = _client(disk, 'devA');
    a.newNote('01A', 'привет', {'title': 'A'});
    a.newNote('01B', 'заметка', {'title': 'B'});
    final r = await a.sync();
    expect((r['push'] as Map)['pushed'], ['01A', '01B']);
    expect(a.items.values.any((i) => i.dirty), isFalse);

    final b = _client(disk, 'devB');
    final rb = await b.sync();
    expect(((rb['pull'] as Map)['applied'] as List).cast<String>()..sort(),
        ['01A', '01B']);
    expect(b.getNote('01A').$1, 'привет');
  });

  test('idle when no changes', () async {
    final disk = FakeDisk();
    final a = _client(disk);
    a.newNote('01A', 'x', {'title': 't'});
    await a.sync();
    final r = await a.sync();
    expect(r['idle'], isTrue);
  });

  test('concurrent edit merges both sides', () async {
    final disk = FakeDisk();
    final a = _client(disk, 'devA');
    a.newNote('01A', 'line1\nline2\nline3', {'title': 't'});
    await a.sync();
    final b = _client(disk, 'devB');
    await b.sync(); // pull baseline
    a.setNote('01A', 'line1-editedA\nline2\nline3', {'title': 't'});
    b.setNote('01A', 'line1\nline2\nline3-editedB', {'title': 't'});
    await a.sync(); // A wins the file race
    final rb = await b.sync(); // B: lost_update? no: pull-merge-push
    final text = b.getNote('01A').$1;
    expect(text.contains('line1-editedA'), isTrue);
    expect(text.contains('line3-editedB'), isTrue);
    expect((rb['push'] as Map)['pushed'], ['01A']);
  });

  test('file race postcondition lost update', () async {
    final disk = FakeDisk();
    final a = _client(disk, 'devA');
    a.newNote('01A', 'base', {'title': 't'});
    await a.sync();
    final b = _client(disk, 'devB');
    await b.sync();

    // C чужой стороны пишет после нашего read-before-write sha() — см. _Racer.
    b.transport = _Racer(disk);
    b.setNote('01A', 'base + local edit', {'title': 't'});
    final r = await b.sync();
    // post-condition видит чужой хеш -> ретраи исчерпаны -> lost_update,
    // правка остаётся dirty (ничего не потеряно)
    expect((r['push'] as Map)['lost_update'], isTrue);
    expect(b.items['01A']!.dirty, isTrue);
    expect(r['attempts'], 3);
  });

  test('deletion wins over older remote copy', () async {
    final disk = FakeDisk();
    final a = _client(disk, 'devA');
    a.newNote('01A', 'x', {'title': 't'});
    await a.sync();
    final b = _client(disk, 'devB');
    await b.sync();
    b.deleteNote('01A');
    await b.sync();
    // A был офлайн с not-dirty копией
    await a.sync();
    expect(a.items.containsKey('01A'), isFalse);
    expect(a.tombstones.containsKey('01A'), isTrue);
  });

  test('stale snapshot after failed push does not resurrect', () async {
    // Deadlock resurrection (порт test_stale_snapshot_after_failed_push_no_resurrect):
    // push не закрепился (post-check sha != snap_sha, retry тянет тот же
    // старый снапшот). Локальный tombstone обязан победить remote item с
    // updatedAt <= deletedAt: item НЕ возвращается в applied, tombstone
    // сохраняется, и победивший контейнер на диске не содержит item.
    final disk = FakeDisk();
    final a = _client(disk, 'devA');
    a.newNote('01X', 'текст', {'title': 't'});
    await a.sync(); // 01X на «диске»

    final stale = _StalePush(disk);
    a.transport = stale;
    a.deleteNote('01X');
    final r = await a.sync();
    expect((r['push'] as Map)['lost_update'], isTrue); // пуш не закрепился
    expect(a.items.containsKey('01X'), isFalse); // zombie не воскрес
    expect(a.tombstones.containsKey('01X'), isTrue);
    final pull = r['pull'];
    if (pull is Map) {
      expect((pull['applied'] as List).contains('01X'), isFalse);
    }
    // транспорт чинится — следующий цикл обязан запушить без 01X
    stale.force = true;
    final r2 = await a.sync();
    expect((r2['push'] as Map)['lost_update'], isNot(true));
    final doc = parseContainer(disk.data!, mk);
    expect((doc['items'] as List).map((e) => (e as Map)['id']),
        isNot(contains('01X')));
    expect((doc['tombstones'] as List).map((e) => (e as Map)['id']),
        contains('01X'));
  });

  test('local tombstone win drops id from remote set: no zombie re-apply',
      () async {
    // Тот же deadlock, но в старом снапшоте рядом с item лежит и remote
    // tombstone. С багом победивший локальный tombstone не вычёркивает id
    // из remote_ids, цикл по remote tombstones считает item «resurrected
    // upstream» и пропускает удалённый remote tombstone; локальный tombstone
    // (TTL истёк за офлайн) вычищается purge'ом, и retry-цикл
    // pull->lost_update->pull ре-применяет zombie через main-ветку
    // (it == null -> applied). Фикс: при победе tombstone id НЕ должен
    // считаться живым на remote (remoteIds.remove), чтобы удалённый remote
    // tombstone применился и deletion осталась жива.
    final disk = FakeDisk();
    final a = _client(disk, 'devA');
    a.newNote('01X', 'текст', {'title': 't'});
    await a.sync(); // item 01X на диске
    // «удалить навсегда» долетело криво: в контейнере item НЕ вычищен, но
    // tombstone уже лежит (deletedAt позже item.updatedAt, TTL свежий).
    a.tombstones['01X'] = {
      'id': '01X',
      'deletedAt': '2030-01-01T00:00:00.000Z',
      'deletedBy': 'devB',
      'ttlExpiry': '2030-04-01T00:00:00Z',
    };
    final snapMixed = a.snapshotBuild(); // item + tombstone в одном снапшоте
    await disk.put(snapMixed);
    a.tombstones.remove('01X');

    final v = _client(disk, 'devV');
    await v.sync(); // victim тянет item (remote tombstone пропущен by-design)
    v.ttlDays = -1; // device офлайн дольше TTL: локальный tombstone просрочен
    v.deleteNote('01X');
    final stale = _StalePush(disk);
    v.transport = stale;
    final r = await v.sync();
    expect((r['push'] as Map)['lost_update'], isTrue);
    // retry-цикл pull->lost_update->pull не имеет права ре-применить zombie
    expect((r['pull'] as Map)['applied'].contains('01X'), isFalse);
    expect(v.items.containsKey('01X'), isFalse);
    expect(v.tombstones.containsKey('01X'), isTrue); // tombstone жив
    // транспорт чинится: победивший контейнер без item, с tombstone
    stale.force = true;
    final r2 = await v.sync();
    expect((r2['push'] as Map)['lost_update'], isNot(true));
    final doc = parseContainer(disk.data!, mk);
    expect((doc['items'] as List).map((e) => (e as Map)['id']),
        isNot(contains('01X')));
    expect((doc['tombstones'] as List).map((e) => (e as Map)['id']),
        contains('01X'));
  });

  test('edit after delete resurrects as conflict', () async {
    final disk = FakeDisk();
    final a = _client(disk, 'devA');
    a.newNote('01A', 'x', {'title': 't'});
    await a.sync();
    final b = _client(disk, 'devB');
    await b.sync();
    b.deleteNote('01A');
    await b.sync();
    // A правит локально (dirty поверх удаления); updatedAt выставляем явно
    // строго позже deletedAt (wall-clock tie по мс делал тест недетерминированным)
    a.setNote('01A', 'recovery edit', {'title': 't'});
    a.items['01A']!.updatedAt = '2999-01-01T00:00:00.000Z';
    await a.sync();
    expect(a.items.containsKey('01A'), isTrue);
    expect(a.items['01A']!.dirty, isFalse);
    expect(a.tombstones.containsKey('01A'), isFalse);
    final rb = await b.sync();
    final pull = rb['pull'] as Map;
    expect(
        (pull['conflicted'] as List).contains('01A') ||
            (pull['applied'] as List).contains('01A'),
        isTrue);
    expect(b.getNote('01A').$1, 'recovery edit');
  });

  test('tombstone ttl purge', () async {
    final disk = FakeDisk();
    final a = _client(disk);
    a.newNote('01A', 'x', {'title': 't'});
    await a.sync();
    a.deleteNote('01A');
    a.ttlDays = -1; // просроченный TTL
    a.tombstones['01A']!['ttlExpiry'] = '2000-01-01T00:00:00Z';
    await a.sync();
    expect(a.tombstones, isEmpty);
    final doc = parseContainer(disk.data!, mk);
    expect(doc['tombstones'], isEmpty);
  });

  test('pending put recovery acks without remerge', () async {
    final disk = FakeDisk();
    final a = _client(disk);
    a.newNote('01A', 'x', {'title': 't'});
    final snap = a.snapshotBuild();
    await disk.put(snap);
    a.pendingPut = {
      'snapshotId': 'X',
      'sha': await disk.sha(),
      'itemIds': ['01A'],
    };
    final r = await a.sync();
    expect(r['recovered'], ['01A']);
    expect(a.items['01A']!.dirty, isFalse);
  });

  test('ghost persister signals', () async {
    final disk = FakeDisk();
    final calls = <(String, bool)>[];
    final a = _client(disk);
    a.ghostPersister = (i, g, u) => calls.add((i, g != null));
    a.newNote('01A', 'x', {'title': 't'});
    await a.sync();
    expect(calls.contains(('01A', true)), isTrue); // ghost after ack
    a.deleteNote('01A');
    expect(calls.contains(('01A', false)), isTrue); // removal signal
  });

  test('unsupported schema refuses', () {
    final pt = Uint8List.fromList(utf8.encode(
        '{"header": {"schema": 99}, "items": [], "tombstones": []}'));
    final n = _rand(24);
    final blob = Uint8List.fromList([
      ...utf8.encode('PNV1'),
      ...n,
      ...xsecretboxSeal(mk, n, pt, containerAad),
    ]);
    expect(() => parseContainer(blob, mk), throwsA(isA<ContainerError>()));
  });
}

/// Зеркало StalePush(FakeDisk) из test_disk.py: PUT не закрепился — get/sha
/// всегда показывают старую запись, пока force=false; force=true — победившая
/// запись видна (sha() никогда != sha нашего PUT, пока force=false).
class _StalePush implements DiskTransport {
  final FakeDisk inner;
  bool force = false;
  _StalePush(this.inner);

  @override
  Future<Uint8List?> get() => inner.get();

  @override
  Future<void> put(Uint8List d) async {
    if (force) await inner.put(d); // иначе PUT в никуда
  }

  @override
  Future<String?> sha() => inner.sha();
}

/// Зеркало Racer(FakeDisk) из test_disk.py: sha() #1 — честный baseline,
/// каждый последующий sha() сначала пишет чужую запись (inner.data + b"x").
class _Racer implements DiskTransport {
  final FakeDisk inner;
  bool fired = false;
  _Racer(this.inner);

  @override
  Future<Uint8List?> get() => inner.get();

  @override
  Future<String?> sha() async {
    if (!fired) {
      fired = true;
      return inner.sha(); // честный baseline
    }
    // между PUT и post-condition — чужая запись
    await inner.put(Uint8List.fromList([...inner.data!, 0x78]));
    return inner.sha();
  }

  @override
  Future<void> put(Uint8List d) => inner.put(d);
}
