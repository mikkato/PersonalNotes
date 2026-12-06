// v1.9.3 регресс: tombstone от «удалить навсегда» обязан долететь до Диска
// и погасить zombie («Без имени») на чистомpull.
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

  test('purge-tombstone доезжает до контейнера: zombie не воскресает', () async {
    final db = AppDatabase(NativeDatabase.memory());
    final dao = Dao(db);
    final disk = FakeDisk();

    // --- устройство A: заметка залита на Диск ---
    final a = core.DiskSyncClient(_mk, 'devA', disk);
    a.newNote('01Z0MB13', 'текст', {'title': 'текст'});
    await a.sync();

    // --- телефон пользователя: pull ---
    final s1 = DiskDriftStore(db);
    final b1 = core.DiskSyncClient(_mk, 'android', disk);
    await s1.hydrate(b1);
    s1.attach(b1);
    final r1 = await b1.sync();
    expect(r1['pull']['applied'], contains('01Z0MB13'));
    await s1.persist(b1);

    // --- purgeLocal-путь оркестратора: tombstone в meta + meta_dirty + удаление строк
    final now = core.nowIso();
    final exp = DateTime.now().toUtc().add(const Duration(days: 90))
        .toIso8601String().split('.').first.replaceAll('+00:00', 'Z');
    await dao.metaSet('pn.tombstones', jsonEncode([
      {'id': '01Z0MB13', 'deletedAt': now, 'deletedBy': 'android', 'ttlExpiry': exp}
    ]));
    await dao.metaSet('pn.meta_dirty', '1');
    await dao.deleteItems(['01Z0MB13']);

    // --- syncNow после purge: новый клиент (как в _client()) ---
    final s2 = DiskDriftStore(db);
    final b2 = core.DiskSyncClient(_mk, 'android', disk);
    await s2.hydrate(b2);
    s2.attach(b2);
    expect(b2.metaDirty, isTrue,
        reason: 'hydrate обязан восстановить meta_dirty — иначе idle убьёт push');
    final r2 = await b2.sync();
    expect(r2['idle'], isNot(true),
        reason: 'неаккнутый tombstone запрещает idle');
    await s2.persist(b2);

    // контейнер на «Диске» больше не содержит zombie-item
    final doc = core.parseContainer(disk.data!, _mk);
    final ids = ((doc['items'] as List).cast<Map>()).map((s) => s['id']);
    expect(ids, isNot(contains('01Z0MB13')));

    // --- любое другое устройство: чистый pull ---
    final fresh = core.DiskSyncClient(_mk, 'tablet', disk);
    final rf = await fresh.sync();
    expect(rf['idle'], isNot(true)); // первый цикл всегда pull
    expect(fresh.items.containsKey('01Z0MB13'), isFalse,
        reason: 'purged note resurrected (zombie)!');

    await db.close();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
