import 'dart:convert';

import 'package:pncore/pncore.dart' as core;

import '../db/database.dart';
import '../db/dao.dart';

/// Drift-backed store for the snapshot sync over ONE E2EE container on
/// Yandex Disk (pncore DiskSyncClient): hydrate items/ghosts/tombstones/
/// counter/pendingPut from SQLite at start, persist back after each sync
/// cycle. Dirty rows in DB *are* the outbox (`WHERE dirty=1 ORDER BY id`).
///
/// MAJOR-2 (kept): every item write goes through Dao.upsertDecrypted /
/// Dao.deleteItem so the FTS5 index stays in sync — pull-applied notes must
/// be findable.
/// MINOR-2 (kept): ghosts no longer in the model are deleted locally.
///
/// Disk-sync state that used to live in the server (cursor / journal) is now
/// local meta: pn.remote_base (ciphertext sha), pn.remote_snap (snapshotId),
/// pn.counter, pn.tombstones (JSON), pn.pending_put (JSON, crash-recovery
/// ack). Atomicity of these individual meta keys is not critical: the
/// authoritative "did our write land" check is remoteBaseHash/pendingPut.sha
/// vs transport.sha() at the start of the next cycle.
class DiskDriftStore {
  final AppDatabase db;
  final Dao dao;
  DiskDriftStore(this.db) : dao = Dao(db);

  /// ids touched since the last persist (fed by ghostPersister; ghosts are
  /// the authoritative "this changed" signal — every applied change writes a
  /// ghost, tombstones call the persister with null).
  final Set<String> _touched = {};
  final Set<String> _deleted = {};

  /// v1.7: wipe/markAllDirty bump dbEpoch — an in-flight cycle persisting an
  /// older snapshot must abort (wipe vs sync race).
  int _epoch = 0;
  Future<bool> _epochIntact() async =>
      (int.tryParse(await dao.metaGet('dbEpoch') ?? '0') ?? 0) == _epoch;

  Future<void> hydrate(core.DiskSyncClient c) async {
    _epoch = int.tryParse(await dao.metaGet('dbEpoch') ?? '0') ?? 0;
    for (final r in await db.select(db.items).get()) {
      c.items[r.id] = core.LocalItem(
          r.id, r.kind, r.bodyEnvelopeB64, jsonDecode(r.openMeta) as Map,
          r.version, r.syncedVersion, r.updatedAt, r.dirty);
    }
    for (final g in await db.select(db.ghosts).get()) {
      // DiskSyncClient keeps a plain (envelope, openMeta, version) tuple;
      // its ghost-updated side-map is session-scoped (fallback: item
      // updatedAt), same as the py disk.py client after a restart.
      c.ghosts[g.id] = (g.baseEnvelopeB64, jsonDecode(g.baseOpenMeta) as Map,
          g.baseVersion);
    }
    final tombs = await dao.metaGet('pn.tombstones');
    if (tombs != null) {
      try {
        for (final t in (jsonDecode(tombs) as List).cast<Map>()) {
          c.tombstones[t['id'] as String] = Map.of(t);
        }
      } catch (_) {
        // corrupt meta — rebuild from the next remote snapshot (fail-safe:
        // worst case a very old delete re-appears, never data loss)
      }
    }
    c.remoteBaseHash = await dao.metaGet('pn.remote_base');
    c.remoteSnapshotId = await dao.metaGet('pn.remote_snap');
    c.counter = int.tryParse(await dao.metaGet('pn.counter') ?? '0') ?? 0;
    // v1.9.3: tombstone из purgeLocal пишется в meta, а ядро живёт одну
    // синхронизацию — флаг «есть неаккнутые meta-изменения» обязан
    // переживать цикл, иначе idle-проверка гасит push и «Без имени»
    // навсегда остаётся живым в контейнере (воскресает при чистой установке).
    c.metaDirty = await dao.metaGet('pn.meta_dirty') == '1';
    final pending = await dao.metaGet('pn.pending_put');
    if (pending != null) {
      try {
        c.pendingPut = jsonDecode(pending) as Map<String, dynamic>;
      } catch (_) {
        c.pendingPut = null;
      }
    }
  }

  /// Wire the crash-safety hooks. Call after hydrate, before sync().
  void attach(core.DiskSyncClient c) {
    c.ghostPersister = (id, ghost, updatedAt) {
      if (ghost == null) {
        _deleted.add(id);
      } else {
        _touched.add(id);
      }
      // actual writes land in persist() (one transaction)
    };
  }

  Future<void> _writeDiff(core.DiskSyncClient c) async {
    for (final id in _deleted) {
      await dao.deleteItem(id); // item + ghost + FTS row in one txn (dao)
    }
    for (final id in _touched) {
      final it = c.items[id];
      if (it == null) {
        await dao.deleteItem(id);
        continue;
      }
      await _upsert(c, it);
      final g = c.ghosts[id];
      if (g != null) {
        await db.into(db.ghosts).insertOnConflictUpdate(
            GhostsCompanion.insert(
                id: id,
                baseEnvelopeB64: g.$1,
                baseOpenMeta: jsonEncode(g.$2),
                baseVersion: g.$3,
                baseUpdatedAt: it.updatedAt));
      }
    }
  }

  Future<void> _upsert(core.DiskSyncClient c, core.LocalItem it) async {
    // v1.9.2 (live-баг «заметка стала Без имени»): строка могла быть
    // отредактирована ЛОКАЛЬНО уже после hydrate этого цикла (saveNote
    // поднимает version). Слепой upsert устаревшей моделью затирал свежий
    // текст и снимал dirty — правка погибала и в БД, и в контейнере.
    // version монотонен: БД впереди модели ⇒ локальная правка mid-cycle,
    // оставляем её — dirty-строка уйдёт в следующем цикле.
    final cur = await (db.select(db.items)
          ..where((t) => t.id.equals(it.id)))
        .getSingleOrNull();
    if (cur != null && cur.version > it.version) return;
    String text = '';
    Map meta = const {};
    try {
      final (t, m) = c.getNote(it.id);
      text = t;
      meta = m;
    } catch (_) {
      // undecryptable rows keep FTS empty but must not block persistence
    }
    await dao.upsertDecrypted(
        id: it.id,
        kind: it.kind,
        envelopeB64: it.body,
        openMeta: it.openMeta,
        version: it.version,
        syncedVersion: it.syncedVersion,
        updatedAt: it.updatedAt,
        dirty: it.dirty,
        text: text,
        meta: meta);
  }

  /// Persist the full model + sync state after a sync cycle (or a partial
  /// mid-cycle failure), in one transaction.
  Future<void> persist(core.DiskSyncClient c) async {
    await db.transaction(() async {
      if (!await _epochIntact()) return; // wipe happened mid-cycle — abort
      // v1.9.4 (рой): merge-union tombstone'ов ДО записи строк. purgeLocal
      // может влететь ПОСЛЕ hydrate этого цикла (мьютекс не берёт): его
      // tombstone обязан пережить persist И запретить этому циклу ре-вставить
      // уже удалённую строку снизу (иначе zombie живёт и в БД, и в пуше).
      final strayTombs = <String, Map>{};
      final rawTombs = await dao.metaGet('pn.tombstones');
      if (rawTombs != null) {
        try {
          for (final t in (jsonDecode(rawTombs) as List).cast<Map>()) {
            strayTombs[t['id'] as String] = Map.of(t);
          }
        } catch (_) {}
      }
      var strayUnacked = false;
      for (final e in strayTombs.entries) {
        final mine = c.tombstones[e.key];
        if (mine == null) {
          c.tombstones[e.key] = e.value;
          strayUnacked = true;
        } else if (((e.value['deletedAt'] as String?) ?? '')
                .compareTo(mine['deletedAt'] as String? ?? '') >
            0) {
          c.tombstones[e.key] = e.value;
          strayUnacked = true;
        }
      }
      // v1.7.9 (C3): rows changed AFTER hydrate (dirty=1 in DB, absent from
      // c.items) are not yet sent — deleting them would kill a new note
      // before its first PUT.
      final dbRows = await db.select(db.items).get();
      for (final r in dbRows) {
        if (c.items.containsKey(r.id)) continue;
        if (r.dirty) continue; // local edit/new — waits for its own push
        await dao.deleteItem(r.id);
      }
      for (final it in c.items.values) {
        // mid-cycle purge: строка удалена «навсегда», а модель цикла её ещё
        // содержит — upsert воскресил бы zombie в БД
        if (c.tombstones.containsKey(it.id)) continue;
        await _upsert(c, it);
      }
      for (final e in c.ghosts.entries) {
        await db.into(db.ghosts).insertOnConflictUpdate(
            GhostsCompanion.insert(
                id: e.key,
                baseEnvelopeB64: e.value.$1,
                baseOpenMeta: jsonEncode(e.value.$2),
                baseVersion: e.value.$3,
                baseUpdatedAt: c.items[e.key]?.updatedAt ?? ''));
      }
      // MINOR-2: ghosts absent from c.ghosts are pruned on the remote side
      final dbGhostIds = {
        for (final g in await db.select(db.ghosts).get()) g.id
      };
      for (final orphan in dbGhostIds.difference(c.ghosts.keys.toSet())) {
        await (db.delete(db.ghosts)..where((t) => t.id.equals(orphan))).go();
      }
      // disk-sync state (meta JSON — see class doc on why this is fine)
      await dao.metaSet(
          'pn.tombstones', jsonEncode(c.tombstones.values.toList()));
      // v1.9.3: переносим неаккнутые meta-изменения через рестарт клиента
      if (c.metaDirty || strayUnacked) {
        c.metaDirty = true; // mid-cycle purge обязан улететь в ближайшем пуше
        await dao.metaSet('pn.meta_dirty', '1');
      } else {
        await dao.metaDelete('pn.meta_dirty');
      }
      await dao.metaSet('pn.remote_base', c.remoteBaseHash ?? '');
      await dao.metaSet('pn.remote_snap', c.remoteSnapshotId ?? '');
      await dao.metaSet('pn.counter', '${c.counter}');
      if (c.pendingPut != null) {
        await dao.metaSet('pn.pending_put', jsonEncode(c.pendingPut));
      } else {
        await dao.metaDelete('pn.pending_put');
      }
      _touched.clear();
      _deleted.clear();
    });
  }

  /// Remove an item entirely (used by purge; hidden trash rows stay).
  Future<void> remove(String id) => dao.deleteItem(id);
}
