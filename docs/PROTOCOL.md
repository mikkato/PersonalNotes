# PersonalNotes Protocol v1 (M1) — CONTRACT, fixed 2026-11-28

Все реализации (server Django, pncore-py, pncore-dart, pncore-ts) обязаны следовать этому документу буквально. Любое расхождение = баг.

## 1. Аккаунт и мастер-ключ (E2EE)

- Логин: сервер проверяет пароль сам (Argon2, Django). Мастер-ключ нигде не передаётся.
- **Master key (клиент):** `MK = Argon2id(password, salt=KDF_SALT, m=64MiB, t=3, p=1, 32B)`,
  где `KDF_SALT = SHA256("pn/v1|" + lowercase(email))` (32B, детерминированный — recovery без хранения соли на сервере).
  Domain separation: `MK = HKDF-SHA256(ikm=Argon2id(...), salt="pn/mk", info="", 32B)`.
- Recovery kit (генерится клиентом при первом входе, скачиванием `.pnrecovery.json`):
  `{"v":1,"email":...,"kdf":{"alg":"argon2id","m":65536,"t":3,"p":1},"masterKeyHex":...,"createdAt":...}`
  Файл НЕ шифруется — пользователь хранит сам. Сервер его не видит.

## 2. Конверт заметки (wire format)

Поля `body` в JSON API — base64 (canonical RFC 4648, с паддингом) от **item envelope**:

```
envelope = version_byte(0x01) || wrappedDEK(24+24+32+16) || sealedMeta || sealedBody
wrappedDEK = nonce24 || DEK_ciphertext (XChaCha20-Poly1305, key=MK, AAD = item_id||"dek")
  (DEK_ciphertext = 32B DEK зашифрованный; Poly1305 tag 16B)
sealedMeta = nonce24 || ct+tag   XChaCha20-Poly1305, key=DEK, AAD = item_id||"meta"
sealedBody = nonce24 || ct+tag   XChaCha20-Poly1305, key=DEK, AAD = item_id||"body"
```

- `DEK` — 32 случайных байта на заметку (tag/folder: DEK тоже есть, body = JSON ниже).
- `item_id` — ASCII ULID строка, как AAD без null-терминатора.
- Расшифровка только на клиенте. Сервер хранит/отдаёт base64 как opaque.

**sealedMeta (после деки) = UTF-8 JSON:**
```json
{"title":"...","tags":["a","b"],"pinned":false,"folderId":"ULID|null","markdown":true,"deleted":false,"trashedAt":null}
```
**sealedBody = JSON:** `{"text":"...content..."}` (tag/folder items: `{"name":"...","index":0}`).
Заголовок = первая строка `text` (title в meta — кэш для списка, обновляется при каждом сохранении).

## 3. openMeta (видно серверу; camelCase)

```json
{"deleted":false,"sortKey":"0|hV...","folderOpenId":"ULID|null","published":false}
```
- `folderOpenId` = id папки как opaque-ULID (не название — названия в sealedMeta).
- `sortKey` — fractional index строка, порядок pinned внутри клиента.
- `published:true` ставится PUT'ом только вместе с publish-снимком (см. §6).

## 4. API (M1 поверх существующего M0)

Существует (M0): `/api/auth/{register,login,refresh,logout}`, `/api/items` (POST create, GET list),
`/api/items/<id>` (PUT, If-Match: version → 409 {server}), `/api/sync/changes?cursor=&limit=`,
`/api/events` SSE, `/api/devices`, `/admin/`. Изменений формата M0 нет: `body` просто становится base64 envelope'ом вместо plaintext.

Новое (M1):
```
GET  /api/items/<id>/revisions?limit=50&offset=0   → {"revisions":[{"version":N,"createdAt":iso,"body":"b64"}]}
GET  /api/items/<id>/revisions/<version>           → {"version":N,"createdAt":iso,"body":"b64"}
POST /api/items/<id>/revert {"toVersion":N}  (If-Match как PUT) → 200 item: сервер копирует body+openMeta
      ревизии N в текущий item (version+1, новая ревизия создаётся обычно)
POST /api/items/<id>/publish  {"slug":"abc","snapshotHtml":"..."} → 200 {"url":"/p/abc/"}
DELETE /api/items/<id>/publish → 200
GET  /p/<slug>/  → публичный HTML (без auth), или 404
```
Хранение ревизий: таблица `ItemRevision(item,version,body_blob,open_meta,created_at)`,
создаётся при каждом успешном PUT. Кап: хранить все до 100 версий; дальше — каждую 10-ю (версии, кратные 10) + последняя.
`GET /api/items/<id>/revisions` отдаёт доступные.

Ошибки: единый `{"error":msg,...}`; 401/403/404/409; 409 conflict содержит `server` = полный item.

## 5. Слияние (3-way merge, клиентская библиотека pncore)

Вход: `base` (ghost), `local`, `remote` — каждый `{text, meta}` (расшифрованные).
Правила канона:
1. **text**: diff-match-patch 3-way (word-level): общие правки объединяются; пересекающиеся области — remote-first, local-правки сохраняются в `<<<<<<< PersonalNotes local\n...\n=======\n...\n>>>>>>> PersonalNotes remote`. Если один из = base → берётся другой без маркеров.
2. **tags**: union(base→local, base→remote) с удалёнными: тег удалён, только если удалён в обеих ветках; итог — отсортирован по (base-порядок, затем новые по алфавиту).
3. **pinned/folderId/markdown**: LWW по `updatedAt`; равенство → remote.
4. `deleted`: true если true в обеих; в одной → false + `conflict:deleted:true` в meta.
Результат merge детерминирован и **ассоциативен на практике**; проверяется векторами.

Канонические векторы: `pn-core/vectors/*.json` — каждый файл:
`{"name":..., "base":{text,meta,updatedAt}, "local":{...}, "remote":{...}, "expected":{text,meta,flags?}}`.
Генератор — pncore-py. Все реализации обязаны проходить все векторы (utf-8, включая рус./эмодзи).

## 6. Клиентский sync-протокол (pncore)

Состояние клиента: локальная БД SQLite c таблицами `items(id, kind, body_envelope_b64, openMeta, version, synced_version, updated_at, dirty)`, `ghosts(id, base_envelope_b64, base_openMeta, base_version)`, `cursor(int)`, плюс FTS5 `items_fts(id, title, text)` (plaintext только локально, при E2EE).

Push: для каждого dirty — `PUT If-Match: synced_version`:
- 200 → ghost=local, synced_version=новая version.
- 409 → merge(base=ghost, local, remote=server.item): чистый merge (без маркеров) → PUT с новой If-Match; с маркерами → сохраняем результат в local как обычную заметку (маркеры видимы юзеру) и PUT'им.
Pull: `GET /api/sync/changes?cursor=`, применить изменения (не трогать dirty-local без push-ответа; dirty + remote change = merge путь).
Итог cursor=nextCursor. Всё идемпотентно.

## 7. Крипто-примитивы (канон)

XChaCha20-Poly1305: libsodium (`crypto_aead_xchacha20poly1305_ietf_encrypt/decrypt`),
nonce 24B CSPRNG на каждую операцию (не переиспользуется). Argon2id: `argon2` (libsodium `crypto_pwhash` **не** использовать — нужен именно Argon2id standard params из §1; pynacl/argon2-cffi `Type.ID`).
HKDF-SHA256 — из standard библиотеки языка (RFC 5869).
CSPRNG — ОС. Тест-векторы MK: в `pn-core/vectors/mk.json` (пароли фикс., ожидаемый MK hex) — генерирует pncore-py.

## 8. Идентификаторы/даты

ULID Crockford base32 uppercase, 26 символов (клиент генерирует для create). Даты — ISO8601 UTC с ms. Версии int, старт 1.

---

## Rev 1.1 (M3) — аддитивные дельты контракта (добавлено 2026-11-28; секции §1–§8 заморожены и не переписаны)

Ниже — дельты PERF_RELIABILITY, уже реализованные на сервере и в pncore-py. Всё
аддитивно: клиенты, не знающие про Rev 1.1, продолжают работать по §1–§8.

### R1.1-1. Tombstone-события удаления в change feed (B5)

Физическое удаление `Item` (admin/queryset/delete()) теперь НЕ стирает историю:
сервер пишет `Change(op="delete", item=NULL, item_id_snapshot=<ULID>)`. В
`GET /api/sync/changes` такое событие отдаётся как:

```json
{"op":"delete","seq":N,"item":{"id":"<item_id_snapshot>","deleted":true}}
```

`item` в delete-событии содержит ТОЛЬКО `id` и `deleted:true` (ни body, ни
openMeta). Клиенты обязаны: удалить item+ghost из локальной модели, сдвинуть
cursor на `seq`. Это единственный канал hard-delete — soft-delete по-прежнему
обычный upsert с `openMeta.deleted=true`.

### R1.1-2. openMeta LWW-мердж и семантика полного remote на 409 (B3.1)

При 409 сервер отдаёт `server` = ПОЛНЫЙ item (§4 остаётся в силе). Клиентский
мердж openMeta (pncore `merge_open_meta(full_remote=True)`) на этом пути
трактует remote как канонический снимок: ключ, присутствующий в ghost(base) и
ОТСУТСТВУЮЩИЙ в ответе сервера, — серверное УДАЛЕНИЕ ключа (симметрично
локальному удалению). Нетронутый локально такой ключ удаляется; изменённый
локально поверх удаления — local wins. Ключи, добавленные локально и не
виденные сервером, сохраняются. На частичных (не-409) путях отсутствие ключа
по-прежнему означает no-change, НЕ удаление. Формулировка §4/§5 о том, что
сервер openMeta не мержит (мердж клиентский), остаётся верной.

### R1.1-3. 400 на нечисловые query-параметры (B8)

`?limit=`/`?cursor=`/`?offset=` не-число → `400 {"error":...}` (раньше — 500).
Отрицательные числа клампятся в допустимый диапазон, не 400.

### R1.1-4. Прочее (не меняет wire-формат)

- SQLite-транзакции сервера: `BEGIN IMMEDIATE` (transaction_mode=IMMEDIATE) +
  retry на «database is locked»; клиентских видимых эффектов нет.
- MCP-кэш: `batch()` откатывает всю транзакцию при исключении внутри пачки
  (полуприменённая пачка не персистится).
- pncore `ghost_persister` получает сигнал удаления `(item_id, None,
  updatedAt)` при tombstone — caller обязан стереть ghost из своей БД;
  tombstone поверх не-аканутых локальных правок попадает в
  `pull()['conflicted']`.
