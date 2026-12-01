import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:pncore/pncore.dart' as core;

import 'database.dart';

/// One note row with decrypted display fields (plaintext never leaves the
/// in-memory projection; DB holds plaintext only in items_fts — design §3).
class NoteRow {
  final String id;
  final String kind;
  final String envelopeB64;
  final Map openMeta;
  final int version;
  final int syncedVersion;
  final String updatedAt;
  final bool dirty;
  final String title;
  final String text;
  final Map meta;
  /// v1.7: конверт не открылся текущим MK. Такая строка — НЕ пустая заметка:
  /// любые пути записи (saveNote/pin/trash/restore/editor) обязаны её отклонять,
  /// иначе пустой placeholder перезапечатает и затрёт реальный контент на сервере.
  final bool undecryptable;

  NoteRow({
    required this.id,
    required this.kind,
    required this.envelopeB64,
    required this.openMeta,
    required this.version,
    required this.syncedVersion,
    required this.updatedAt,
    required this.dirty,
    required this.title,
    required this.text,
    required this.meta,
    this.undecryptable = false,
  });

  bool get deleted => meta['deleted'] == true;
  bool get pinned => openMeta['pinned'] == true || meta['pinned'] == true;
  String? get folderId => openMeta['folderOpenId'] as String?;
  List<String> get tags =>
      (meta['tags'] as List?)?.cast<String>() ?? const [];

  /// MINOR-4: cheap re-stamp of bookkeeping fields for cache hits (text/meta
  /// are keyed on envelope, so they cannot drift without a new envelope).
  NoteRow copyWith(
          {int? version, int? syncedVersion, String? updatedAt, bool? dirty}) =>
      NoteRow(
          id: id,
          kind: kind,
          envelopeB64: envelopeB64,
          openMeta: openMeta,
          version: version ?? this.version,
          syncedVersion: syncedVersion ?? this.syncedVersion,
          updatedAt: updatedAt ?? this.updatedAt,
          dirty: dirty ?? this.dirty,
          title: title,
          text: text,
          meta: meta);
}

/// Escapes a user query for FTS5 MATCH: wrap in double quotes, doubling
/// embedded quotes (fuzz target: quotes in query must not throw).
String ftsEscape(String query) {
  final words = query
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty)
      .map((w) => '"${w.replaceAll('"', '""')}"*')
      .join(' ');
  return words.isEmpty ? '' : words;
}

class Dao {
  final AppDatabase db;
  Dao(this.db);

  /// Upsert item + ghost + FTS row in one transaction; decrypts for FTS/index.
  Future<NoteRow> upsertDecrypted({
    required String id,
    required String kind,
    required String envelopeB64,
    required Map openMeta,
    required int version,
    required int syncedVersion,
    required String updatedAt,
    required bool dirty,
    required String text,
    required Map meta,
  }) async {
    final title = (meta['title'] as String?) ??
        (!text.contains('\n') ? text : text.substring(0, text.indexOf('\n')));
    final row = NoteRow(
      id: id,
      kind: kind,
      envelopeB64: envelopeB64,
      openMeta: openMeta,
      version: version,
      syncedVersion: syncedVersion,
      updatedAt: updatedAt,
      dirty: dirty,
      title: title,
      text: text,
      meta: meta,
    );
    await db.transaction(() async {
      await db.into(db.items).insertOnConflictUpdate(ItemsCompanion.insert(
            id: id,
            kind: kind,
            bodyEnvelopeB64: envelopeB64,
            openMeta: jsonEncode(openMeta),
            version: version,
            syncedVersion: syncedVersion,
            updatedAt: updatedAt,
            dirty: Value(dirty),
          ));
      await _rebuildFts(id, title, text, meta);
    });
    return row;
  }

  Future<NoteRow> saveDecrypted(core.SyncClient c, String id) async {
    final it = c.items[id]!;
    final (text, meta) = c.getNote(id);
    return upsertDecrypted(
      id: id,
      kind: it.kind,
      envelopeB64: it.body,
      openMeta: it.openMeta,
      version: it.version,
      syncedVersion: it.syncedVersion,
      updatedAt: it.updatedAt,
      dirty: it.dirty,
      text: text,
      meta: meta,
    );
  }

  Future<void> _rebuildFts(String id, String title, String text, Map meta) async {
    final tags = (meta['tags'] as List?)?.join(' ') ?? '';
    await db.customStatement(
      'DELETE FROM items_fts WHERE id = ?', [id]);
    await db.customStatement(
      'INSERT INTO items_fts(id, title, text, tags) VALUES (?, ?, ?, ?)',
      [id, title, text, tags]);
  }

  Future<void> deleteItem(String id) async {
    await db.transaction(() async {
      await (db.delete(db.items)..where((t) => t.id.equals(id))).go();
      await (db.delete(db.ghosts)..where((t) => t.id.equals(id))).go();
      await db.customStatement('DELETE FROM items_fts WHERE id = ?', [id]);
    });
  }

  /// v1.7: пакетное удаление в ОДНОЙ транзакции («Очистить список» раньше
  /// шло N отдельными txn — убийство процесса посреди цикла оставляло
  /// полупустую корзину).
  Future<void> deleteItems(List<String> ids) async {
    if (ids.isEmpty) return;
    await db.transaction(() async {
      for (final id in ids) {
        await (db.delete(db.items)..where((t) => t.id.equals(id))).go();
        await (db.delete(db.ghosts)..where((t) => t.id.equals(id))).go();
        await db.customStatement('DELETE FROM items_fts WHERE id = ?', [id]);
      }
    });
  }

  Future<NoteRow?> loadItem(core.SyncClient c, String id) async {
    final it = c.items[id];
    if (it == null) return null;
    try {
      final (text, meta) = c.getNote(id);
      return await upsertDecrypted(
        id: id,
        kind: it.kind,
        envelopeB64: it.body,
        openMeta: it.openMeta,
        version: it.version,
        syncedVersion: it.syncedVersion,
        updatedAt: it.updatedAt,
        dirty: it.dirty,
        text: text,
        meta: meta,
      );
    } catch (_) {
      return null;
    }
  }

  Future<List<NoteRow>> allNotes(core.SyncClient c) async {
    final rows = await db.select(db.items).get();
    final out = <NoteRow>[];
    for (final r in rows) {
      if (r.kind != 'note') continue;
      final n = loadItem(c, r.id);
      final v = await n;
      if (v != null) out.add(v);
    }
    return out;
  }

  /// FTS search: snippet(title) highlighted; returns id → snippet.
  Future<Map<String, String>> search(String query, {int limit = 50}) async {
    final q = ftsEscape(query);
    if (q.isEmpty) return {};
    final rows = await db.customSelect(
      'SELECT id, snippet(items_fts, 1, \'<b>\', \'</b>\', \'…\', 12) AS sn '
      'FROM items_fts WHERE items_fts MATCH ? LIMIT ?',
      variables: [Variable.withString(q), Variable.withInt(limit)],
    ).get();
    return {
      for (final r in rows)
        r.data['id'] as String: r.data['sn'] as String,
    };
  }

  Future<void> setDirty(String id, bool dirty) => (db.update(db.items)
        ..where((t) => t.id.equals(id)))
      .write(ItemsCompanion(dirty: Value(dirty)));

  /// v1.2 ФИЧА 5: переезд на другой сервер — вся локальная база выгружается
  /// заново: items dirty=true (ghost-строки НЕ трогаем — база для merge),
  /// курсор сбрасывается в 0 (meta-ключ DriftSyncStore).
  Future<void> markAllDirtyAndResetCursor() => db.transaction(() async {
        await db.customUpdate('UPDATE items SET dirty = 1');
        await metaSet('cursor', '0');
        await _bumpEpoch(); // v1.7
      });

  /// v1.2 ФИЧА 7: полная зачистка локальных данных (items/ghosts/FTS).
  /// Логины, MK (secure storage) и настройки НЕ трогаем.
  Future<void> wipeAllLocal() => db.transaction(() async {
        await db.delete(db.items).go();
        await db.delete(db.ghosts).go();
        await db.customStatement('DELETE FROM items_fts');
        await metaSet('cursor', '0');
        await _bumpEpoch(); // v1.7
      });

  /// v1.7.9: есть ли хоть одна локальная строка (для гейта смены аккаунта
  /// на LoginScreen — пустая база не требует подтверждения сброса).
  Future<bool> anyLocalRows() async {
    final q = db.select(db.items)..limit(1);
    return (await q.get()).isNotEmpty;
  }

  /// v1.7: поколение БД — сигнал in-flight sync-циклам сбросить свой снимок
  /// (см. DriftSyncStore._epochIntact).
  Future<void> _bumpEpoch() async {
    final cur = int.tryParse(await metaGet('dbEpoch') ?? '0') ?? 0;
    await metaSet('dbEpoch', '${cur + 1}');
  }

  Future<List<String>> dirtyIds() async {
    final q = db.select(db.items)..where((t) => t.dirty.equals(true));
    final rows = await q.get();
    final ids = rows.map((r) => r.id).toList()..sort();
    return ids;
  }

  // ---- sync_meta / settings ----
  Future<String?> metaGet(String key) async {
    final row = await (db.select(db.syncMeta)
          ..where((t) => t.key.equals(key)))
        .getSingleOrNull();
    return row?.value;
  }

  Future<void> metaSet(String key, String value) =>
      db.into(db.syncMeta).insertOnConflictUpdate(
          SyncMetaCompanion.insert(key: key, value: value));

  Future<void> metaDelete(String key) =>
      (db.delete(db.syncMeta)..where((t) => t.key.equals(key))).go();

  Future<String?> settingGet(String key) async {
    final row = await (db.select(db.settings)
          ..where((t) => t.key.equals(key)))
        .getSingleOrNull();
    return row?.value;
  }

  Future<void> settingSet(String key, String value) =>
      db.into(db.settings).insertOnConflictUpdate(
          SettingsCompanion.insert(key: key, value: value));
}
