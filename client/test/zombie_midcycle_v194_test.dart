// v1.9.4 регресс (рой): purgeLocal в середине sync-цикла не должен
// затираться persist'ом цикла и ре-вставляться upsert'ом.
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/sync/store.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

void _ensureSqliteLib() {
  if (!Platform.isWindows) return;
  final local = File('sqlite3.dll');
  if (local.existsSync()) {
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.windows,
        () => ffi.DynamicLibrary.open(local.absolute.path));
  }
}

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 11));

class FakeDisk implements core.DiskTransport {
  Uint8List? data;
  @override
  Future<Uint8List?> get() async => data;
  @override
  Future<void> put(Uint8List d) async => data = d;
  @override
  Future<String?> sha() async =>
      data == null ? null : sha256.convert(data!).toString();
}

void main() {
  _ensureSqliteLib();

  test('purge mid-cycle переживает persist того же цикла', () async {
    final db = AppDatabase(NativeDatabase.memory());
    final dao = Dao(db);
    final disk = FakeDisk();

    // A заливает заметку
    final a = core.DiskSyncClient(_mk, 'devA', disk);
    a.newNote('01Z0MID1', 'текст', {'title': 'текст'});
    await a.sync();

    // B начинает цикл: hydrate (в модели есть 01Z0MID1), sync-раунд...
    final s1 = DiskDriftStore(db);
    final b1 = core.DiskSyncClient(_mk, 'android', disk);
    await s1.hydrate(b1);
    s1.attach(b1);
    await b1.sync();
    await s1.persist(b1);

    final s2 = DiskDriftStore(db);
    final c = core.DiskSyncClient(_mk, 'android', disk);
    await s2.hydrate(c);
    s2.attach(c);
    // ...во время сетевого раунда юзер жмёт «удалить навсегда» (purgeLocal:
    // tombstone в meta + meta_dirty + удаление строки; мьютекс не берёт)
    final now = core.nowIso();
    final exp = DateTime.now().toUtc().add(const Duration(days: 90))
        .toIso8601String().split('.').first.replaceAll('+00:00', 'Z');
    await dao.metaSet('pn.tombstones', jsonEncode([
      {'id': '01Z0MID1', 'deletedAt': now, 'deletedBy': 'android', 'ttlExpiry': exp}
    ]));
    await dao.metaSet('pn.meta_dirty', '1');
    await dao.deleteItems(['01Z0MID1']);

    // цикл завершился network_error до pull/push -> persist(c) с устаревшей
    // моделью (item ещё в c.items, tombstones пустые)
    await s2.persist(c);

    // tombstone пережил persist и flag выставлен
    final metaTombs = jsonDecode(await dao.metaGet('pn.tombstones') ?? '[]');
    expect((metaTombs as List).map((t) => t['id']), contains('01Z0MID1'),
        reason: 'persist затёр mid-cycle tombstone');
    expect(await dao.metaGet('pn.meta_dirty'), '1');
    // upsert не ре-вставил удалённую строку
    final rows = await db.select(db.items).get();
    expect(rows.map((r) => r.id), isNot(contains('01Z0MID1')),
        reason: 'persist ре-вставил purge-нутую строку (zombie в БД)');
    // модель тоже обновлена — следующий цикл её запушит
    expect(c.tombstones.containsKey('01Z0MID1'), isTrue);
    expect(c.metaDirty, isTrue);

    // следующий цикл (гипотетически упавший) запушил бы tombstone;
    // симулируем успех напрямую: новый клиент + sync
    final s3 = DiskDriftStore(db);
    final c3 = core.DiskSyncClient(_mk, 'android', disk);
    await s3.hydrate(c3);
    s3.attach(c3);
    final r3 = await c3.sync();
    expect(r3['idle'], isNot(true));
    await s3.persist(c3);
    final doc = core.parseContainer(disk.data!, _mk);
    final ids = ((doc['items'] as List).cast<Map>()).map((s) => s['id']);
    expect(ids, isNot(contains('01Z0MID1')),
        reason: 'tombstone так и не долетел до контейнера');

    await db.close();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
