# PERF & RELIABILITY FIXES — реализация по аудиту PERF_RELIABILITY.md

Дата: 2026-11-28. Ветка HEAD 18666a5 + фиксы интегратора. Три набора зелёные
с регресс-тестами на каждую находку:

```
server:     51 passed, 46 warnings in 6.98s     (было 40)
pn-core/py: 88 passed in 6.00s                  (было 77; канон-векторы byte-exact — suite доказывает)
mcp:        42 passed in 10.56s                 (было 35)
```

## Матрица finding → fix → test

| # | Находка | Fix | Регресс-тест |
|---|---|---|---|
| 1 (ранг A1) | N+1 в `_item_payload`: `it.changes.order_by("-seq")` на каждую строку changes-фида (203 query/страница) | `server/core/views.py`: `_item_payload(it, seq)` — seq приходит из `Change.seq` (select_related остаётся); в feed tombstone-ветка для `item=None` | `server/tests/test_perf_reliability.py::test_changes_feed_query_count_constant` (≤5 запросов на 50 строк + eq seq/seq) |
| 2 (A2) | N+1 в `GET /api/items` + no-op `select_related()`/`prefetch_related("changes")` | Убраны; `annotate(max_seq=Max("changes__seq"))` — 1 запрос на весь список | `test_items_list_query_count_constant` |
| 3 (A4/B2) | Параллельные PUT → `database is locked` 500 (deferred→write upgrade) | `settings.py`: `OPTIONS={"timeout":10,"transaction_mode":"IMMEDIATE"}` (Django 6.1 поддерживает) + `views.retry_on_locked` на `item_detail`/`refresh` (4 повтора, экспоненциальная пауза, только locked/busy) | `test_sqlite_immediate_transaction_mode`, `test_retry_on_locked_retries_then_succeeds`, `test_item_detail_wrapped_by_retry` |
| 4 (B4) | `pncore.pull()` = одна страница за вызов (условие `nextCursor==cursor` истинно всегда) | `sync.py::pull`: цикл «пустая страница → выход»; полная страница → следующий GET; лишнего запроса на неполной странице нет | `pn-core tests/test_sync_perf.py::test_pull_consumes_all_pages` (500 изменений = 1 pull), `test_pull_loop_extra_get_only_when_full` |
| 5 (B3.3) | Cursor двигался ДО применения item | Курсор — после успешного apply каждого item; `on_page_committed(cursor)` хук после всей страницы (caller пишет apply+cursor одним SQLite-txn; контракт для M2 Flutter) | `test_on_page_committed_fires_after_apply`, `test_cursor_not_advanced_when_apply_raises` |
| 6 (B3.1) | 409-merge тиранил локальный openMeta (`om = dict(server.openMeta)`) | `sync.merge_open_meta()`: поключевой 3-way LWW (base=ghost; tie→server как merge._lww; локальное удаление не-тронутым ключом переживает) | `test_merge_open_meta_*` (4 шт.), сквозной `test_push_409_merge_preserves_local_openmeta` |
| 7 (B3.2) | Ghost'ы in-memory, нет persistence | `SyncClient.ghost_persister(item_id,(env,om,ver),updatedAt)` — optional callback, вызывается из единственной точки `_set_ghost` (ack + pull-apply). Контракт M2: писать в SQLite с synchronous=FULL | `test_ghost_persister_called_on_ack_and_pull` |
| 8 (B6) | Replay refresh старше `previous_hash` = «unknown refresh», семья жива; гонка двойной ротации | Модель `RefreshTokenHistory` (хрон вытесненных хэшей семьи, миграция 0004); refresh: lookup+ротация в одном `transaction.atomic()` (IMMEDIATE = single-flight), условный `UPDATE ... WHERE current_hash=<old>` (n==0 → access-only); replay из хрона → revoke всей семьи; мёртвая строка `DeviceSession.filter = None` удалена | `test_refresh_replay_older_token_kills_family`, `test_refresh_grace_and_normal_flow_preserved` (grace-семантика прежняя — старый `test_refresh_rotation_and_revoke` зелёный) |
| 9 (B7) | `bus.publish` из worker-потока в asyncio.Queue (не thread-safe) | `bus.py`: подписчик запоминает свой running loop; publish из чужого потока → `loop.call_soon_threadsafe`; реестр под `threading.Lock` | `test_bus_publish_from_worker_thread_delivers`, `test_bus_publish_same_loop_still_works` |
| 10 (A6-upsert) | MCP: commit+fsync на каждый upsert (2678 ms/200 items) | `LocalCache.batch()`/`_write()`: счётчик глубины, один commit на пачку; `Session._apply_cache` обёрнут в batch | `test_batch_single_commit` (≥2× быстрее solo, фактически ~1 коммит против N), `test_batch_commits_at_outermost_exit` |
| 11 (A6-sort/rank 9) | `list_notes`: Python-сортировка всей таблицы (178 ms/20k) | SQL `ORDER BY pinned_sql DESC, COALESCE(key,'') DESC, id ASC LIMIT/OFFSET`; pinned через `json_extract(meta,'$.pinned')`, tag-фильтр через `json_each(tags)`; created=COALESCE(created_at,updated_at) — семантика прежняя | `test_list_notes_sql_order_pagination`, `test_list_notes_pinned_first_sql`, `test_list_notes_tag_filter_in_sql` + старые `test_list_notes_returns_sealed_pinned_and_markdown`/`sort_created` без изменений |
| 12 (B5) | Hard-delete: `Change.item CASCADE` — событие delete невозможно; MCP-кэш вечно показывал удалённое | Рекомендация документа «tombstone перед physical delete» реализована полностью: `Change.item` → `SET_NULL null=True` + `item_id_snapshot`; `pre_delete`-сигнал Item пишет `op="delete"`; feed отдаёт tombstone `{id, deleted:true}`; pncore.pull и MCP Session (`_OpRecorder` уже читал op) убирают item | `test_hard_delete_emits_delete_change` (server), `test_delete_tombstone_removes_item` (pncore), существующий mcp `test_incremental_pull_updates_fts_and_removes_deleted` |
| 13 (B5-minor) | `_apply_cache` писал dirty-строки в кэш с локальной версией | Пишутся только non-dirty (серверно-подтверждённый plaintext) | `test_dirty_not_written_to_cache` |
| 14 (B8) | `?limit=abc` → 500 | `_int_param()` c клампингом lo/hi для `cursor`/`limit` (changes) и `limit`/`offset` (revisions) → 400 + `error` | `test_bad_limit_cursor_return_400` |
| 15 (A3-minor) | Retention-scan тянул версии в Python; `bus.publish` переспрашивал seq | Кап — один SQL `DELETE` с `Mod(version,10)`; все `bus.publish(...)` принимают `ch.seq` из созданного `Change` | покрыто `test_changes_feed_query_count_constant` / `test_items_list_query_count_constant` + полный retention-тест `test_m1.test_retention_cap` без изменений |
| 16 (B10-minor) | `previous_hash` без индекса | `db_index=True` (миграция 0004) | — (схема, covered миграцией) |
| 17 (B9-minor) | register: 3 отдельных commit'а | **Не делал** — см. «Отклонения» | — |

## Отклонения от аудита и решения

1. **B9 (register в transaction.atomic)** — не тронуто: аудитор сам оценил «OK on
   scale», а регистрация — редкий нерегрессируемый путь; риск менять auth-путь без
   тестового давления выше пользы. Легко добавляется одной строкой при желании.
2. **Индекс `(user_id, seq)` на `core_change`** — не добавлен: контроль-замер
   аудита показал шум (rowid==seq), фикс не требуется.
3. **`?limit=-5`** — клампится к 1 (как прежний `min(max(...))`), а не 400:
   мусорный *не-числовой* параметр — 400 (главная жалоба B8), отрицательный
   — безвредный clamp, обратная совместимость с текущими клиентами.
4. **Ghost-merge ключей openMeta**: «отсутствие ключа на сервере» трактуется как
   no-change, а не удаление (wire-сервер отдаёт полный словарь только на PUT,
   удалений ключей из JSON не выразить без tombstone-протокола). Локальное
   удаление (ключ пропал локально, сервер = base) переживает — тест есть.
5. **SSE-токен в query / nginx access_log (B7 dop.)** — вне границ задачи
   (deploy/*.conf не в scope server/**); зафиксировано здесь как известный
   follow-up.
6. **A5 (argon2 p=1), B11 (ULID monotonic, LWW 'Z' vs '+00:00'), A7, B1, B10
   (WAL/Litestream допущения)** — по аудиту это «зафиксировать, не менять» /
   домены Flutter и PROTOCOL-канона (векторы заморожены); изменений нет.

## Побочные изменения контракта (намеренные)

- `Change.item` теперь nullable (миграция `0004_perf_reliability`), добавлены
  `Change.item_id_snapshot`, `RefreshTokenHistory`, индекс `previous_hash`.
- `GET /api/sync/changes` может отдавать элемент `{"op":"delete",
  "item":{"id":...,"deleted":true}}` без тела — новые клиенты (pncore.pull) это
  понимают; старые просто проигнорируют item без version.
- `SyncClient` получил два optional-параметра (`ghost_persister`,
  `on_page_committed`) в конце dataclass-полей — позиционные существующие
  вызовы не затронуты.
- MCP-кэш не хранит не-ack'нутые dirty-заметки (был показ не-серверного
  plaintext — окно B5-minor).
