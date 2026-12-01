import 'dart:convert';

import 'package:pncore/pncore.dart' as core;

import '../db/database.dart';
import '../db/dao.dart';

/// Drift-backed store for pncore SyncClient (design §4, checklist 18):
/// hydrate items/ghosts/cursor from SQLite at start, persist back after each
/// sync phase. Dirty rows in DB *are* the outbox (`WHERE dirty=1 ORDER BY id`).
///
/// MAJOR-2: every item write goes through Dao.upsertDecrypted / Dao.deleteItem
/// so the FTS5 index stays in sync — pull-applied notes must be findable.
/// MINOR-2: ghosts no longer in the model (server tombstone/prune) are
/// deleted locally in the same transaction.
/// MINOR-3 (B3.3/B4): onPageCommitted commits cursor + touched items + ghosts
/// in ONE drift transaction per page; pncore pull awaits it before the next
/// page (cursor and items apply atomically — no crash-resurrect).
class DriftSyncStore {
  final AppDatabase db;
  final Dao dao;
  DriftSyncStore(this.db) : dao = Dao(db);

  /// ids touched since the last page commit (fed by ghostPersister; ghosts
  /// are the authoritative "this changed" signal in pncore — every applied
  /// change writes a ghost, tombstones call the persister with null).
  final Set<String> _touched = {};
  final Set<String> _deleted = {};

  /// v1.7: номер поколения локальной БД. wipe/markAllDirty поднимают его —
  /// persist/commitPage синхронного цикла обязаны прерваться, иначе in-flight
  /// sync воскресит «очищенную» базу старым снимком (гонка wipe vs sync).
  int _epoch = 0;
  Future<bool> _epochIntact() async =>
      (int.tryParse(await dao.metaGet('dbEpoch') ?? '0') ?? 0) == _epoch;

  Future<void> hydrate(core.SyncClient c) async {
    _epoch = int.tryParse(await dao.metaGet('dbEpoch') ?? '0') ?? 0;
    for (final r in await db.select(db.items).get()) {
      c.items[r.id] = core.LocalItem(
          r.id, r.kind, r.bodyEnvelopeB64, jsonDecode(r.openMeta) as Map,
          r.version, r.syncedVersion, r.updatedAt, r.dirty);
    }
    for (final g in await db.select(db.ghosts).get()) {
      c.ghosts[g.id] = core.Ghost(
          g.baseEnvelopeB64, jsonDecode(g.baseOpenMeta) as Map,
          g.baseVersion, g.baseUpdatedAt);
    }
    c.cursor = int.tryParse(await dao.metaGet('cursor') ?? '0') ?? 0;
  }

  /// Wire the crash-safety hooks (PERF B3.2/B3.3). Call after hydrate,
  /// before sync().
  void attach(core.SyncClient c) {
    c.ghostPersister = (id, ghost, updatedAt) {
      if (ghost == null) {
        _deleted.add(id);
      } else {
        _touched.add(id);
      }
      // actual writes land in the page commit transaction (crash-atomic)
    };
    c.onPageCommitted = (cursor) => commitPage(c, cursor);
  }

  /// MINOR-3: one transaction per page — items + ghosts + cursor.
  Future<void> commitPage(core.SyncClient c, int cursor) =>
      db.transaction(() async {
        // v1.7: локальная база была вычищена/помечена параллельно — этот
        // цикл оперирует устаревшим снимком, не пишем его.
        if (!await _epochIntact()) return;
        await _writeDiff(c);
        await dao.metaSet('cursor', '$cursor');
        _touched.clear();
        _deleted.clear();
      });

  Future<void> _writeDiff(core.SyncClient c) async {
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
                baseEnvelopeB64: g.envelope,
                baseOpenMeta: jsonEncode(g.openMeta),
                baseVersion: g.version,
                baseUpdatedAt: g.updatedAt));
      }
    }
  }

  Future<void> _upsert(core.SyncClient c, core.LocalItem it) async {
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

  /// Final persist after a full sync(): everything the model knows +
  /// orphan cleanup (MINOR-2), in one transaction.
  Future<void> persist(core.SyncClient c) async {
    await db.transaction(() async {
      if (!await _epochIntact()) return; // v1.7: см. commitPage
      // tombstoned rows (B5): gone from the model — drop item + ghost + FTS.
      // v1.7.9 (C3): модель снята на hydrate в начале цикла — строки,
      // созданные/изменённые ПОСЛЕ этого (dirty=1 в БД, их нет в c.items),
      // ещё не отправлены: удалять их нельзя, иначе новая заметка гибнет до
      // первого POST.
      final dbRows = await db.select(db.items).get();
      for (final r in dbRows) {
        if (c.items.containsKey(r.id)) continue;
        if (r.dirty) continue; // локальная правка/новое — ждёт своей отправки
        await dao.deleteItem(r.id);
      }
      for (final it in c.items.values) {
        await _upsert(c, it);
      }
      for (final e in c.ghosts.entries) {
        await db.into(db.ghosts).insertOnConflictUpdate(
            GhostsCompanion.insert(
                id: e.key,
                baseEnvelopeB64: e.value.envelope,
                baseOpenMeta: jsonEncode(e.value.openMeta),
                baseVersion: e.value.version,
                baseUpdatedAt: e.value.updatedAt));
      }
      // MINOR-2: ghosts absent from c.ghosts are server-pruned — remove them
      final dbGhostIds = {
        for (final g in await db.select(db.ghosts).get()) g.id
      };
      for (final orphan in dbGhostIds.difference(c.ghosts.keys.toSet())) {
        await (db.delete(db.ghosts)..where((t) => t.id.equals(orphan))).go();
      }
      await dao.metaSet('cursor', '${c.cursor}');
      _touched.clear();
      _deleted.clear();
    });
  }

  /// Remove an item entirely (used by purge; hidden trash rows stay).
  Future<void> remove(String id) => dao.deleteItem(id);
}
