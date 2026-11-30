import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

import 'schema.dart';

part 'database.g.dart';

@DriftDatabase(tables: [Items, Ghosts, SyncMeta, Settings])
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  AppDatabase.open() : super(driftDatabase(name: 'personalnotes'));

  @override
  int get schemaVersion => 1;

  /// v1.7: UI-isolate и WorkManager-isolate держат два соединения к одной
  /// базе. Без WAL второй писатель получает SQLITE_BUSY мгновенно; busy_timeout
  /// заставляет его ждать. In-memory БД (тесты) WAL не поддерживает — молча
  /// пропускаем.
  @override
  Future<void> beforeOpen(QueryExecutor executor, OpeningDetails details) async {
    // ВАЖНО: именно executor.runCustom — customStatement здесь дедлочит
    // (база ещё не открыта, statement в очередь открытия).
    for (final p in [
      'PRAGMA journal_mode=WAL;',
      'PRAGMA busy_timeout=5000;',
    ]) {
      try {
        await executor.runCustom(p, []);
      } catch (_) {}
    }
    await super.beforeOpen(executor, details);
  }

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          await customStatement(itemsFtsCreate);
        },
        // v1.7: страховка от white-crash при первом же повышении schemaVersion
        onUpgrade: (m, from, to) async {
          // пустые ячейки на будущие миграции; каждая — if (from < N) {...}
        },
      );
}
