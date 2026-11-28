# PERF & RELIABILITY AUDIT — PersonalNotes (HEAD 18666a5)

Дата: 2026-11-28. Метод: реальные пробы (Django test client + `CaptureQueriesContext`,
`EXPLAIN QUERY PLAN`, `httpx.MockTransport`, потоковые гонки) на машине
Windows 11 / AMD Ryzen (AuthenticAMD Family 26) + аудит кода. Нагрузочная база:
21 user, 168 515 строк `core_change` (~84% от целевых 200k заметок, SPEC §3).
Все три uv-набора на HEAD зелёные: pncore 77 passed, server 40 passed, mcp 35 passed.

Скрипты зондов лежат вне репо (`$TMPDIR/pnbench/*.py`), репозиторий не изменялся
кроме этого файла.

---

## TOP-10 (ранжировано по impact)

| # | Действие | Часть | Ожидаемый эффект |
|---|---|---|---|
| 1 | Убрать N+1 в `_item_payload`: `seq` уже есть у `Change`/в контексте — не дёргать `it.changes.order_by("-seq")` на каждую строку (views.py:176) | A | GET /api/sync/changes: 203 запроса → 2 на страницу; 50 ms → ~6 ms (замерено) |
| 2 | SQLite-транзакции записей в режиме IMMEDIATE (`DATABASES.OPTIONS.transaction_mode="IMMEDIATE"`) + retry на `database is locked` | B | Ликвидация 500-к при параллельных PUT (замерено: оба писателя падают) |
| 3 | `pncore.pull()` потребляет ровно ОДНУ страницу за вызов — while-цикл недостижим (sync.py:245-248) | B | Устранение «зависания» лага >200 изменений; критично для M2 Flutter |
| 4 | В `pull()` двигать `self.cursor` ПОСЛЕ применения item, а не до (sync.py:221); для M2 — атомарность «apply+cursor» в одном SQLite-txn | B | Нет потери изменений при исключении в mid-apply |
| 5 | `bus.publish` из thread-pool → `loop.call_soon_threadsafe` (bus.py:20) | B | SSE-уведомления не теряются при uvicorn --threads 8 |
| 6 | MCP `LocalCache`: один транзакшн на пачку upsert вместо commit на строку (cache.py:122) | A | Pull 200 items: 2678 ms → ~30 ms (замерено 13 ms/commit) |
| 7 | `changes`/`revisions_list`: парсить `limit` в try/except — сейчас `?limit=abc` = 500 (views.py:378) | A/B | Нет падений от мусорного query |
| 8 | Refresh-ротация: `select_for_update`/`of` на строку + revoke семьи при replay токента старше `previous_hash` (сейчас «unknown refresh», семья НЕ убивается) | B | RFC 9700 reuse-detection полная; нет гонки двойной ротации |
| 9 | MCP `list_notes`: сортировка LIMIT в SQL, не в Python по всей таблице (cache.py:184-213) | A | 20k notes: 178 ms → 8 ms (замерено) |
| 10 | Потеря локальных `openMeta` при 409-merge: `om = dict(server.openMeta)` затирает локальные правки (sync.py:196) | B | Нет тихой потери меты (sortKey/pinned/folder) в конфликтном окне |

---

## A. PERFORMANCE

### A1. GET /api/sync/changes — N+1 на каждую строку (CRITICAL по impact)

**Evidence (замер):** страница 200 изменений = **203 SQL-запроса** (`CaptureQueriesContext`).
`select_related("item")` (views.py:380) подтягивает item, но `_item_payload` на КАЖДОЙ
строке выполняет `it.changes.order_by("-seq").values_list("seq").first()` (views.py:176) —
prefetch не помогает, потому что это новый ordered-query, а не кэш-сет prefetch'а.

**Тайминги (WARM, 168k changes в таблице):**
- пустая страница (tail): p50 = **1.7 ms**
- страница 200 строк: p50 = **50.0 ms** (~0.24 ms/строка — это N+1)
- страница 1000 строк: **135 ms**, 355 KiB

**Индекс/план.** Отдельного индекса `changes(user_id, seq)` НЕТ, есть только
`core_change_user_id (user_id)` + PK `seq`. EXPLAIN показывает
`SEARCH core_change USING COVERING INDEX core_change_user_id_70c232a8 (user_id=? AND rowid>?)` —
в SQLite rowid == seq (BigAutoField PK), поэтому одиночный индекс по user_id уже
эквивалентен составному (user_id, seq). **Составной индекс не нужен** — контроль-замер
с добавленным `core_change(user_id, seq)`: first-page 0.098 ms → 0.097 ms (шум).
Худший случай «пустой хвост» при 168k строк: p50 = 0.01 ms. Query-план — не проблема.

**FIX (ранг #1):** передавать `c.seq` в `_item_payload` вторым аргументом; для
`GET /api/items` — `annotate(max_seq=Max("changes__seq"))` одним запросом. Ожидаемо
200-страничная выборка ~5–6 ms.

### A2. GET /api/items — тот же N+1 + бесполезный prefetch (MAJOR)

**Evidence:** 200 items = **204 запроса** (замер). views.py:186:
`select_related()` без аргументов — no-op; `prefetch_related("changes")` обнуляется
ordered-запросом внутри `_item_payload` (prefetched cache используется только для
не-установленного related-менеджера). Задача упоминала RemovedInDjango2028 warning на
views.py:160 — **фактически warnings нет** (замер с `warnings.catch_warnings` на
Django 6.1.3 пуст); реальная проблема строки 186 — описанный выше no-op.

**FIX:** как в A1; удалить пустой `select_related()` и `prefetch_related("changes")`.

### A3. PUT /api/items/<id> — 18 запросов, p50 6.7 ms (OK по scale; MINOR тюнинг)

**Замер:** POST p50 = 5.7 / p95 = 7.6 ms; PUT (800 B body) p50 = 6.7 / p95 = 9.7 ms.
18 запросов на PUT: 2 на auth (user+session), ревизия get_or_create, SELECT всех
версий для retention-капа, DELETE, 2× `it.changes.order_by("-seq")` после commit
(views.py:243 — дубль запросаseq для bus.publish). Для ≤50 юзеров — в пределах цели.
MINOR: retention-scan (views.py:61-63) тянет все версии >100 в Python — заменить на
один `DELETE ... WHERE version>100 AND version%10!=0 AND version!=cur`; `bus.publish`
может принять seq из уже созданного `Change`, не переспрашивая БД (−2 query/PUT).

### A4. Параллельные записи: `database is locked` = 500 (CRITICAL, см. также B2)

**Evidence (замер):** два потока, PUT одного item с одинаковым If-Match →
**оба** получили `OperationalError: database is locked` (HTTP 500), несмотря на
`PRAGMA busy_timeout=10000` (apps.py:9). Причина: Django открывает **deferred**
транзакцию; оба держат read-snapshot, оба пытаются upgrade→write — SQLite отвечает
SQLITE_BUSY немедленно (busy-handler не ждёт на upgrade, чтобы не дедлока).
Dockerfile: `uvicorn --workers 1 --threads 8` — потоки гарантированно коллизируют
(автосейв 850 мс × M2 Flutter + MCP + PWA).

**FIX (ранг #2):** `"OPTIONS": {"transaction_mode": "IMMEDIATE", "timeout": 10}`
(Django ≥5.2 поддерживает; на борту 6.1.3) либо обёртка retry на OperationalError
в `_store_revision`-путях. Это же закрывает B2.

### A5. pncore argon2 (m=64 MiB, t=3, p=1) — измерено

**Замер (десктоп Ryzen):** `mk_from_password` p50 = **146 ms**, p95 = 154 ms
(почти всё — Argon2id). На мобильных (p=1, ~1/3 пропускной способности памяти)
реалистично 300–600 ms на анлок. UX-окно: один раз за запуск — приемлемо; НЕ делать
derivation на каждый sync (сейчас и не делают — кэш `_mk` правильный).
`seal/unseal` 20 KB заметки: 0.21 / 0.15 ms — не бутылочное горлышко.
Параллелизм `p=1` — единственная ручка ускорения без смены вектора тест-векторов;
менять нельзя (PROTOCOL §1 канон), зафиксировать в UI-ожиданиях.

### A6. MCP cache (SQLite+FTS5) — EXPLAIN QUERY PLAN замеры (20k notes)

| Операция | Замер | План / диагноз |
|---|---|---|
| FTS5 search + bm25 | p50 = 55 ms | `SCAN f VIRTUAL TABLE INDEX` + `USE TEMP B-TREE FOR ORDER BY` — приемлемо для 20k; на 200k будет ~500 ms — превентивно: перенести join-фильтр `deleted` в post-filter либо принять и ограничить limit (partial index к FTS5 неприменим) |
| list_notes (сортировка в Python по всей таблице) | **178 ms** | `SCAN items` + Python sort + срез 50; тот же запрос с SQL `ORDER BY updated_at DESC LIMIT 50` = **8.4 ms** (замер) → ранг #9 |
| upsert 200 строк (по одному commit через `with self._conn`) | **2678 ms** (13.4 ms/commit, WAL fsync на Windows) | Каждый pull 200 items = ~2.7 с простоя MCP. FIX: одна транзакция на `_apply_cache`/pull-пачку → ~30 ms. Ранг #6 |
| upsert+FTS row replace | внутри upsert | `DELETE+INSERT items_fts` — ок при батчинге |
| folder-фильтр | OK | `SEARCH items USING INDEX items_folder` |
| sanitize_fts_query | OK | `foo" OR 1=1 "bar` → `"foo" AND "OR" AND "1" AND "1" AND "bar"` — операторы обезврежены |

### A7. PWA search/autosave — замеченных проблем нет

`search.ts`: allowlist-экранирование `[^\p{L}\p{N}_\s]→' '` — FTS5-operator injection
невозможен; кириллица сохраняется. `autosave.ts`: машина состояний с явными
транзишенами, debounce 850 мс, «saved = server ack» — семантика соответствует SPEC §2.3.
Tests: 50 vitest green (по коммиту HEAD). Замечаний нет.

---

## B. RELIABILITY

### B1. Ретенция ревизий — проверено, OFF-BY-ONE НЕТ (OK)

Зонд: 116 версий item → выжили 102: версии 1–100, 110, 116 (latest); удалены ровно
[101–109, 111–115]. PROTOCOL §4 «все ≤100, дальше кратные 10 + последняя» —
реализация (views.py:55-65) соответствует строго. Единственный нюанс: кап считается
по `version__gt=100`, т.е. версия 100 хранится всегда — совпадает с «до 100 включительно».
Статус: OK, evidence выше.

### B2. Параллельные PUT → потерянные сохранения (CRITICAL — дублирует A4, здесь как data-loss)

Замер (A4): при гонке Both writers получают 500; если бы один прошёл — проигравший
корректно получил бы 409 (двойная проверка `refresh_from_db` внутри txn, views.py:232-234 —
это хорошо). Но 500 на клиенте-с-авто-ретраем без If-Match при следующем retry может
перезаписать чужую правку stale-состоянием клиента. FIX — transaction_mode=IMMEDIATE +
клиентские retry обязаны перечитывать версию с сервера (pncore push это делает через 409-merge).

### B3. 409-merge: окна потери данных (MAJOR)

1. **sync.py:196** — `om = dict(server.get("openMeta") or {})`: при мердже `openMeta`
   берётся СЕРВЕРНЫЙ целиком; локальные правки openMeta (sortKey, pinned-флаги open-side)
   тихо затираются. FIX: merge ключей `{**local_om, **server_om}` по-ключево, для
   конфликтующих ключей — LWW по updatedAt.
2. **Ghost missing**: `_merge_with_server` (sync.py:185-187) при отсутствии ghost
   берёт base = текущий локальный конверт ⇒ base==local, любой server-diff = «чистый
   remote-apply», правки, совпадающие с базой, не детектируются. Ghost теряется при
   рестарте процесса: **весь SyncClient — in-memory** (items/ghosts/cursor — dataclass
   поля, sync.py:55-58), persistence нет. Crash между «пользователь напечатал» и
   «push ack» = полная потеря несохранённого. Для pncore это приемлемо (M0 библиотека),
   но **M2 Flutter, повторяющий этот шаблон, обязан** хранить ghosts+dirty в SQLite
   (PRAGMA synchronous=FULL для outbox). Зафиксировать в FLUTTER_M2_DESIGN.
3. **Cursor до применения (MAJOR, ранг #4):** sync.py:221 `self.cursor = ch["seq"]`
   выполняется ДО применения item. Исключение (SealError в `_merge_with_server` при
   битом конверте, KeyError) покидает pull с уже сдвинутым курсором → непроменённые
   items пропущены навсегда. Атомарности «apply+cursor» нет. MCP-кэш частично спасает
   (cursor пишется в конец `full_sync`, client.py:85), но in-memory cursor уже испорчен.
   FIX: курсор двигать после успешного применения; в Flutter-движке — один txn на
   «apply N items + UPDATE cursor».

### B4. `pncore.pull()` — одна страница за вызов (MAJOR, ранг #3)

**Evidence (httpx.MockTransport-зонд):** 500 pending изменений, limit=200 →
сделан **1** GET, применено 200, cursor=200, 300 изменений не забраны.
Причина sync.py:245-248: `self.cursor` уже равен `ch["seq"]` последней строки ==
`d["nextCursor"]`, условие `d["nextCursor"] == self.cursor` истинно всегда — второй
итерации while не бывает. Эффект: клиенты с лагом >200 «едут» по 200 за событие.
FIX: `if not d["changes"]: break` + продолжить, если len(changes)==limit.

### B5. MCP cache vs server: hard-delete расходимость (MAJOR)

Запатченная обработка `op=="delete"` (client.py:77-80) — **мёртвый код на сегодня**:
`write_change` никогда не вызывается с `op="delete"` (grep по server/core: 0 вызовов;
trash = soft-delete через openMeta.deleted). Hard-delete возможен только через Django
admin, и `Change.item` — `on_delete=CASCADE` (models.py:126), т.е. при удалении item
исчезают и change-строки: **event о delete не будет никогда**. MCP-кэш (plaintext!)
будет вечно показывать удалённую заметку. FIX: либо `DO_NOTHING`+soft-tombstone
`op="delete"` в change-log перед physical delete, либо периодический full-resync
(`cursor=0`) в MCP. Отдельно: `_apply_cache` пишет в кэш и dirty-строки
(client.py:104 `or it.dirty`) с version=локальной — окно, когда кэш показывает
не-подтверждённый plaintext под локальной (не серверной) версией; писать только non-dirty (MINOR).

### B6. Refresh-семейство: дыры reuse-детекции (MAJOR, ранг #8)

Замеры:
- replay внутри grace (30 с): 200, access без ротации — штатно (grace).
- replay после grace: 401 «reuse detected», семья revoked, новый токен умер — OK.
- **replay токента на 2 ротации старше: 401 «unknown refresh», семья НЕ revoked**
  (замер: revoked=False). `previous_hash` хранит ровно один предыдущий; украденный
  «старый» токен детекции не вызывает. RFC 9700 требует kill семьи на любой replay.
- **гонка двойной ротации:** два параллельных refresh с одним токеном — оба 200,
  выдано ДВА refresh, но в БД сохраняется только последний `current_hash`
  (views.py:152-156, read-modify-write без блокировки). Владелец проигравшего токена
  получает «unknown refresh» на следующем использовании = тихая потеря сессии;
  детекции reuse нет. FIX: `DeviceSession.objects.select_for_update()` (SQLite
  сериализует writer'ов) или условный UPDATE ... WHERE current_hash=<старый>.
- views.py:136 `sess = DeviceSession.filter = None` — мёртвая строка-мина (пишет
  class-атрибут `DeviceSession.filter=None`); удалить (MINOR).

### B7. bus/SSE вне event loop (MAJOR, ранг #5)

bus.py — сырой `asyncio.Queue` + `put_nowait` (строка 20). sync-вьюхи DRF при
uvicorn работают в thread pool; `bus.publish` вызывается из worker-потока
(item_detail и др.), очередь потребляется в event loop (`events.gen`). asyncio.Queue
НЕ thread-safe: put из чужого потока может не разбудить loop / крэшнуть внутренности;
исключение глотается только для QueueFull. Итог: SSE-события молча теряются — клиент
останется до TTL-поллинга (M2 Flutter унаследует). FIX: держать ссылку на loop
(`asyncio.get_running_loop()` в subscribe) и `loop.call_soon_threadsafe(q.put_nowait, seq)`.
Доп.: SSE-токен в query `?access=` → утечка в nginx access-лог (MINOR; добавить
`location = /api/events { access_log off; }` в deploy/nginx-jin.conf).

### B8. `?limit=abc` = 500 (MINOR, ранг #7)

Замер: GET /api/sync/changes?cursor=0&limit=abc → неперехваченный ValueError
(views.py:378). FIX: try/except как для cursor.

### B9. Регистрация вне транзакции (MINOR)

`register` (views.py:84-98): create user → save invite → issue session — 3 отдельных
commit'а (замер: 11 query без единого BEGIN). Crash в середине: user без сессии,
invite не помечен (двойное использование). OK на scale, но обёртка
`transaction.atomic()` — 1 строка.

### B10. WAL / synchronous=normal / Litestream / 1 worker (MINOR, зафиксировать допущения)

- `synchronous=NORMAL` (apps.py:9) + Litestream: при power-loss теряются последние
  commit'ы из чекпоинченных и не-скопированных WAL-сегментов; реплика Litestream'а
  отстаёт на интервал репликации. Для личных заметок с rev-историей приемлемо, но
  «документированное восстановление» (SPEC §72) должно честно указывать RPO ≈
  интервал репликации. Восстановление из replica не чекпоинтит WAL-архив —
  описать процедуру (litestream restore → sqlite3 "PRAGMA wal_checkpoint(TRUNCATE)").
- 1 worker зашит в Dockerfile (`--workers 1`) и bus in-process — верно; добавить
  в deploy-док «>1 worker = SSE мёртв + SQLITE_BUSY» (RESEARCH §87 уже предупреждает).
- `previous_hash` без индекса: `filter(previous_hash=…)` = scan; при ≤50×нескольких
  устройствах — не проблема (MINOR, индекс дешёв).

### B11. ULID/timezone мелочи (MINOR)

- `ulid()` (server и pncore) — random low bits, НЕ monotonic внутри миллисекунды:
  два ULID в одном ms неупорядоченны; sortKey `"0|"+ulid` в MCP tools.py:130 может
  дать нестабильный порядок. FIX для M2: инкрементальное low-bits (canonical ULID).
- Сравнение updatedAt в merge._lww — лексикографическое по ISO-строкам; сервер отдаёт
  `+00:00`-суффикс, клиенты — `Z`: при равных секундах `"…59Z" > "…59.000+00:00"`
  ('Z'>'.'), т.е. tie-break смещён к клиенту. Детерминированно, но задокументировать;
  идеал — всегда нормализовать в `Z` перед записью.
- `TIME_ZONE="Europe/Moscow"` + USE_TZ=True — в БД UTC, корректно; рисков нет.

---

## Матрица severity

| Severity | Находки |
|---|---|
| CRITICAL | A4/B2 (database is locked → 500 при гонке PUT), A1 (N+1 на главном sync-хоте) |
| MAJOR | A2 (N+1 list), B3.1 (openMeta-затирание), B3.3 (cursor до apply), B4 (pull 1 страница), B5 (hard-delete divergence), B6 (reuse-detect + гонка refresh), B7 (bus вне loop), A6-upsert (2.7 s/200 commit) |
| MINOR | A3 (retention-scan, publish query), A6-search/sort, B6-мёртвая строка 136, B8, B9, B10, B11 |
| OK (проверено) | Ретенция ревизий (B1), индекс changes (A1 EQP), sanitize FTS, pwa search/autosave (A7), argon2 UX 146 ms приемлемо |

Все цифры — из прогонов 2026-11-28 на HEAD 18666a5; скрипты: `pnbench/bench_server.py`,
`probe2.py`, `probe_refresh.py`, `probe_race.py`, `probe_pull.py`, `probe_mcp.py`,
`probe_argon.py` (вне репо, восроизводимы).
