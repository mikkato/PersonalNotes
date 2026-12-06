import 'package:drift/drift.dart';

/// items(id, kind, body_envelope_b64, open_meta, version, synced_version,
/// updated_at, dirty) — PROTOCOL §6 / design §3.
class Items extends Table {
  TextColumn get id => text()();
  TextColumn get kind => text()(); // note|tag|folder
  TextColumn get bodyEnvelopeB64 => text()();
  TextColumn get openMeta => text()(); // JSON canonical
  IntColumn get version => integer()();
  IntColumn get syncedVersion => integer()();
  TextColumn get updatedAt => text()(); // ISO UTC ms
  BoolColumn get dirty => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// ghosts(id, base_envelope_b64, base_open_meta, base_version, base_updated_at)
class Ghosts extends Table {
  TextColumn get id => text()();
  TextColumn get baseEnvelopeB64 => text()();
  TextColumn get baseOpenMeta => text()();
  IntColumn get baseVersion => integer()();
  TextColumn get baseUpdatedAt => text()();

  @override
  Set<Column> get primaryKey => {id};
}

/// key: pn_account / device_name / disk_file / pn.counter / pn.remote_base …
/// (token/MK → secure storage)
class SyncMeta extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

class Settings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

const String itemsFtsCreate = '''
CREATE VIRTUAL TABLE items_fts USING fts5(
  id UNINDEXED, title, text, tags,
  tokenize = 'unicode61 remove_diacritics 2')
''';
