# PersonalNotes M2 — Flutter-клиент: дизайн (FROZEN)

Дата: 2026-11-28. Статус: контракт для Кодера. Изменение замороженного решения — только через правку этого файла +owner.
Прочитать перед реализацией: `docs/SPEC.md` §2.1–2.3, §4, §6 (M2); `docs/PROTOCOL.md` все секции; `pn-core/py/pncore/{crypto,merge,sync}.py` (референс); `pn-core/vectors/*.json`.

Канон приоритетов при противоречии: **векторы > pncore-py код > PROTOCOL.md текст > SPEC.md текст**.

---

## 0. Замороженные решения (сводка)

| # | Вопрос | Решение | Почему |
|---|---|---|---|
| D1 | Пакет pncore-dart | **`pn-core/dart/`** (top-level, рядом с `pn-core/py/`) | SPEC §4 называет общий модуль `pn-core`; векторы в `pn-core/vectors/` — Dart-тесты читают `../vectors/*.json` без symlink/копий; чистый Dart, без Flutter-зависимостей → `dart test` без эмулятора |
| D2 | XChaCha20-Poly1305 | **pure-Dart own-impl в pncore-dart**: HChaCha20 (20 строк на ChaCha quarter-round) + ChaCha20-Poly1305 (IETF, 12B nonce) из pointycastle | Проверено: pointycastle **не** содержит XChaCha20-Poly1305 (только ChaCha20-Poly1305 с 12-байтным nonce). `flutter_libsodium` отвергнут: нативный .so = drift «продакшн vs тест», лишний FFI/ABI-риск на Android, а §7 канон — сам алгоритм, не libsodium как библиотека. Одна реализация и в проде, и в тестах; кросс-валидация seal/unseal-раундтрипом против pncore-py |
| D3 | Argon2id | pub **`argon2`** (pure Dart) в фоновом isolate | §7 прямо запрещает libsodium `crypto_pwhash`; нужен эталонный Argon2id(m=65536KiB,t=3,p=1). Pure-Dart проходит `mk.json` без FFI. Скорость на 64MiB — десятки секунд на телефоне → обязательный spinner на экране разблокировки (SPEC это допускает). Если замер Кодера даст >10 c на среднем device — замена на нативный binding **без смены протокола** (API-поверхность D-крипто не меняется), решить по факту замера |
| D4 | Diff для merge | **Порт `difflib.SequenceMatcher` в Dart** (file `sequence_matcher.dart`), пакет `diff_match_patch` НЕ использовать | Референс merge.py — `difflib.SequenceMatcher(autojunk=False)`; векторы генерированы им. У diff_match_patch другой алгоритм (common prefix/suffix + bisect) → другие границы opcode'ов → маркеры конфликтов в других местах → векторы падают. Формулировка SPEC §2.2 «diff-match-patch» недействительна: канон — PROTOCOL §5 + векторы. Порт difflib ~250 строк, детерминирован, тестируется directly |
| D5 | Редактор | **`re_editor` + `re_highlight`** (markdown-подсветка), preview через `flutter_markdown` | SPEC §4 указывает re_editor; документно-редактируемая модель + undo от самой команды Flutter, держит большие документы. CodeTextEditor отвергнут (обёртка над TextField, слабее undo/большие тексты). Live-preview (livemd) — вне M2, только подсветка + preview-toggle |
| D6 | Android scaffold | `android/` **оставить** (org `ru.mytolm`, project `personalnotes` уже верные); app-level файлы (`lib/`, `test/`, `pubspec.yaml`, `pubspec.lock`, `README.md`, `analysis_options.yaml`) **пересоздать** `flutter create --org ru.mytolm --project-name personalnotes --platforms android .` внутри `client/` после удаления старых; затем поверх — наш pubspec | `flutter create` не трогает существующий `android/`; stale pubspec содержит посторонний `material_ui` — мёртвый код, удалить |
| D7 | State management | **Riverpod** (`flutter_riverpod`) | декларируемые async-провайдеры под sync-цикл, testability без BuildContext, без codegen-обязаловки (generator — опционально, MVP без) |
| D8 | Local DB | **drift** + `sqlite3_flutter_libs` (FTS5 включён в стандартной сборке) | PROTOCOL §6 требует SQLite+FTS5; drift даёт type-safe миграции |
| D9 | Publish to web | **вне M2** (M3) | SPEC §6 M3 |

---

## 1. Монорепо (M2-срез)

```
PersonalNotes/
  pn-core/
    py/                    # существующий референс (не трогаем)
    dart/                  # НОВЫЙ: pure-Dart пакет pncore (D1)
      pubspec.yaml         # name: pncore, sdk-only, zero Flutter deps
      lib/pncore.dart      # экспорт
      lib/src/{xchacha,aead,chacha_port,sequence_matcher,merge,crypto,ulid,sync,sync_store_api}.dart
      test/vectors_test.dart      # читает ../vectors/merge-*.json + mk.json (D1)
      test/xinterop_test.dart     # seal→py-unseal fixtures, py seal fixtures→unseal
      test/sequence_matcher_test.dart  # difflib-opcodes golden vs py
    vectors/               # единый источник векторов (py генерит, dart/py читают)
  client/                  # Flutter app (D6)
    pubspec.yaml  lib/  test/  android/(kept)
```

`pn-core/dart` подключается в `client/pubspec.yaml` как `pncore: { path: ../pn-core/dart }`.

---

## 2. pncore-dart: API-поверхность (function-for-function с pncore-py)

### 2.1 `crypto.dart` ↔ `crypto.py`

| pncore-py | pncore-dart | Замечания |
|---|---|---|
| `kdf_salt(email)` | `Uint8List kdfSalt(String email)` | `sha256(utf8("pn/v1\|" + email.toLowerCase()))` |
| `argon2id_raw(pw, salt)` | `Uint8List argon2idRaw(Uint8List pw, Uint8List salt)` | пакет `argon2`, Type.ID, m=65536(KiB), t=3, p=1, len=32 |
| `mk_from_password(email, pw)` | `Uint8List mkFromPassword(String, String)` | + HKDF-SHA256 (salt=`pn/mk`, info=``, 32B). HKDF — свой ~30 строк на `crypto`/pointycastle HMAC, либо `cryptography` pkg; freeze: свой хелпер |
| `_x_encrypt/_x_decrypt` | `xsecretboxSeal(key,nonce,pt,aad)` / `xsecretboxOpen(...)` | XChaCha20-Poly1305 по D2; nonce 24B CSPRNG (`Random.secure`) |
| `seal_note(item_id, mk, text, meta)` | `String sealNote(String itemId, Uint8List mk, String text, Map meta)` | JSON-канон копировать буквально: `jsonEncode` compact + **sort_keys** (в Dart — сериализация map с сортировкой ключей вручную; ensure_ascii=false) |
| `unseal_note` | `({String text, Map meta}) unsealNote(...)` | те же проверки длины/версии, класс ошибок `SealException` |
| `_unseal_segments` / `unseal_tagfolder` | `unsealTagFolder(...)` | тело `{"name":...,"index":int}` |

Константы — один в один: `VERSION_BYTE=0x01`, `NONCE_LEN=24`, `WRAPPED_DEK_LEN=96`.
**Формат wrappedDEK (канон crypto.py docstring, повторить буквально):** `metaLen(24B big-endian) || nonce(24) || DEK_ct(32+tag16)`; envelope = `0x01 || wrappedDEK || sealedMeta || sealedBody`; base64 RFC4648 с паддингом. AAD: `utf8(item_id)+"dek"|"meta"|"body"`.
Реализация XChaCha (D2): `subkey = HChaCha20(key, nonce[0:16])`; `ChaCha20-Poly1305(subkey, nonce=[0x00000000] + nonce[16:24])` — контр-блок 0, Poly1305 key = ChaCha20 keystream block 0, AAD padding 16B по RFC 8439. Тесты XChaCha — RFC 8439/libsodium golden-векторы + kats XChaCha20-Poly1305; interop с pncore-py — через фикстуры `test/fixtures/seal_py.json` (статический JSON в репозитории; генератор `pn-core/py/gen_dart_fixtures.py` запускается вручную, фикстуры коммитятся).

### 2.2 `merge.dart` ↔ `merge.py` (порт 1:1)

Портать **построчно**, включая комментарии-инварианты:

- `tokenize`: Dart RegExp `\s+|\w+|[^\w\s]` с `unicode: true` — ⚠ ` \w` в Dart по умолчанию ASCII-only; флаг `unicode` расширяет `\w` до Unicode_ID_Continue — совпадает с Python `\w`. Проверить golden-вектором merge-10 (ru+emoji). Склейка токенов == исходник (тест-инвариант).
- `SequenceMatcher(None, a, b, autojunk:false).getOpcodes()` → порт по исходнику CPython `difflib.py` (функции `find_longest_match`, `get_matching_blocks`, `get_opcodes`; `junk` пустой, `autojunk` выключен; `b2j` dict — в Dart `HashMap<Rune/int, List<int>>`). Токены — `String` (hash по значению — OK).
- `mergeText(base,local,remote) → (String text, int conflicts)` — diff3-walk из merge.py: `_effWidth`, `_interacts`, chaining зон, маркеры `<<<<<<< PersonalNotes local` / `=======` / `>>>>>>> PersonalNotes remote`, pre/post-`\n` правила буквально.
- `mergeTags`, `_lww` (поля `pinned,folderId,markdown,trashedAt`; дефолты `false,null,true,null`), `merge()` → `{text, meta, updatedAt, flags}`; `title = text.split('\n',1).first`; `deleted`-правило + `flags.deletedConflict`, `meta.conflict={deleted:true}`.
- Порядок ключей в выходном `meta` Map'а значения не имеет (сериализация сортирует), но **`sort_keys=True` при seal — обязателен**.

### 2.3 `ulid.dart` ↔ `sync.py:ulid`

`String ulid({int? tsMs})`: Crockford `0123456789ABCDEFGHJKMNPQRSTVWXYZ`, 26 символов, `value = (ts<<80)|rand(10B)` — §8. `Random.secure`. Свой генератор на `StringBuffer` (~15 строк), пакет не нужен (монотонность в пределах вызова не требуется клиентом — см. sync-py).
`String nowIso()` — ISO8601 UTC с мс: `DateTime.now().toUtc()` → `%Y-%m-%dT%H:%M:%S.%3NZ`.

### 2.4 `sync.dart` ↔ `sync.py:SyncClient`

`SyncClient` с injected `HttpClient`-абстракцией (`abstract class Transport { Future<Resp> request(...) }`) — в prod `http` pkg + refresh-401-retry, в тестах fake (как `transport=` в py). Методы 1:1: `login/refresh/newNote/setNote/getNote(+decCache)/push/_mergeWithServer/_ack/pull/sync`. Правила §6: push dirty sorted-by-id; `synced_version==0 && version==0` → POST, 409 `error=="exists"` → PUT If-Match:0; 409 → merge(ghost, local, server) → re-PUT с `If-Match: synced_version(=server.version)`; pull — не трогать dirty без push-ответа, dirty+remote → merge (остаётся dirty), `cursor=nextCursor` до сходимости. Разница py↔dart: в Dart все методы async; `_ghostUpdated` — поле в ghost-строке (см. §3 таблица ghosts, колонка `base_updated_at`) — **расхождение с py допустимо только в хранении**, семантика та же.

---

## 3. drift-схема (зеркало PROTOCOL §6)

```sql
CREATE TABLE items (
  id TEXT PRIMARY KEY,                 -- ULID
  kind TEXT NOT NULL,                  -- note|tag|folder
  body_envelope_b64 TEXT NOT NULL,
  open_meta TEXT NOT NULL,             -- JSON canonical
  version INTEGER NOT NULL,            -- локальная версия
  synced_version INTEGER NOT NULL,     -- подтверждённая сервером
  updated_at TEXT NOT NULL,            -- ISO UTC ms
  dirty INTEGER NOT NULL DEFAULT 0     -- outbox-флаг (idempotency: повтор PUT того же envelope)
);
CREATE TABLE ghosts (
  id TEXT PRIMARY KEY REFERENCES items(id) ON DELETE CASCADE,
  base_envelope_b64 TEXT NOT NULL,
  base_open_meta TEXT NOT NULL,
  base_version INTEGER NOT NULL,
  base_updated_at TEXT NOT NULL        -- = _ghost_updated из sync.py (перенос в строку, §2.4)
);
CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
  -- key: 'cursor' INTEGER-as-text, 'device_name', 'server_url', 'email',
  --      'access_token','refresh_token' (flutter_secure_storage вместо БД — см. §7 auth)
CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE VIRTUAL TABLE items_fts USING fts5(
  id UNINDEXED, title, text, tags,
  tokenize = 'unicode61 remove_diacritics 2');
```

Правила: plaintext (`title/text/tags`) попадает **только** в `items_fts` и in-memory dec-cache, никогда в `items`. При save/pull: upsert envelope + перестройка FTS-строки данного id в той же транзакции. Поиск: `SELECT id, snippet(items_fts,1,'<b>','</b>','…',12) FROM items_fts WHERE items_fts MATCH ?` (+экранирование кавычек, фаззинг-тест «кавычки в запросе не падают»). Dirty-строки — фактическая outbox (очередь = `WHERE dirty=1 ORDER BY id`, как sorted push в py; отдельной таблицы не заводим). Trash/пин/папки — из расшифрованного meta (client-side фильтр), не из openMeta. База шифрования drift-файла — нет (контент и так E2EE; FTS plaintext на device = accepted, как в PROTOCOL §6).

## 4. Sync-движок и WorkManager

- `SyncOrchestrator` (Riverpod actor-класс, один `Mutex` на цикл): `syncNow() = sync.py:sync()` — push, pull, push2. Триггеры: (a) debounce 2c после save; (b) resume из paused; (c) `Connectivity_plus` → online; (d) SSE `/api/events` — **M2: опционально, за фиче-флагом `FEATURE_SSE=false`** (per SPEC §2.2; сначала polling); (e) WorkManager periodic 15 мин.
- WorkManager: `workmanager: ^0.5.2`, `WmBackgroundTaskPlugin` в `MainActivity`, callback → `initialize()` plugin-адаптер гоняет `SyncOrchestrator.syncNowBackground()` без UI. Ограничение Android: bg- isolate не имеет mk в памяти → **MK хранится разблокированным только пока сессия «unlocked»**; фоновый синк шифрует только если MK доступен в `flutter_secure_storage` (MK обёрнутым device-key). Заморозка: MK кладём в secure storage как есть (Keystore-backed) — фоновый синк работает; логин-разблокировка нужна только после очистки хранилища.
- 409-петля: merge+re-PUT максимум 2 итерации на item за цикл; после — оставить dirty, toast «конфликт», маркеры видны в тексте (§6 PROTOCOL).

## 5. Пакеты (client/pubspec.yaml) — версии заморожены, Кодер сверяет `pub outdated` один раз

| Пакет | Версия | Зачем |
|---|---|---|
| flutter_riverpod | ^2.6.1 | state (D7) |
| drift / drift_flutter (dev: drift_dev, build_runner, sqlite3_flutter_libs ^0.5.32) | ^2.26.0 | БД+FTS5 (D8) |
| re_editor / re_highlight | ^0.3.5 / ^0.0.5 | редактор (D5) |
| flutter_markdown | ^0.7.4 | preview |
| dio | ^5.7.0 | HTTP + refresh-interceptor (401→refresh→retry один раз) |
| workmanager | ^0.5.2 | polling-fallback |
| flutter_secure_storage | ^9.2.2 | MK, refresh-token |
| shared_preferences | ^2.3.2 | тема/шрифт-настройки |
| uuid — нет; ULID | path: ../pn-core/dart | §2.3 |
| argon2, pointycastle (только внутри pncore) | ^2.3.1 / ^3.9.1 | D2/D3 |
| connectivity_plus | ^6.1.0 | триггеры |
| flutter_localizations + intl | SDK | ru/en |

pncore pubspec: `sdk: '>=3.9.0 <4.0.0'`, deps: `pointycastle ^3.9.1`, `argon2 ^2.3.1`, dev: `test`. Dart--only, `flutter` не импортировать никогда (иначе D1 теряет смысл).

## 6. Экраны и state

| Экран | Путь | Контент |
|---|---|---|
| Login | `/login` | server URL + email + password; кнопки Register по инвайту — **нет** (регистрация через web, M2 логин+unlock). Кнопка «Unlock recovery kit» (`.pnrecovery.json`) — нет, M3 |
| Unlock | `/unlock` | ввод пароля → `mkFromPassword` в isolate (compute), spinner «Это займёт ~10 секунд» (D3); ошибка → shake + retry |
| Shell | `/` | NavigationRail (≥600dp: список слева 300px; <600dp — back-stack) + список + редактор (двух-панельный на narrow = стек) |
| Список | внутри shell | поиск (FTS5, подсветка snippet), фильтр тегов (мульти), выбор папки из дерева, сортировки 6 (modified/created/alphabetical × asc/desc), pin-секция сверху (sortKey fractional index в openMeta), swipe-действия (pin/trash), long-press — выбор |
| Редактор | `/n/:id` | re_editor, Markdown-подсветка, toggle preview, checkbox `- [ ]` тап-переключение, save→debounce 2c→setNote+sync, «untitled» до дешифровки (SPEC §7) |
| История | `/n/:id/history` | список ревизий (GET revisions), diff-view (подсветка изменённых строк, свой line-diff), Revert → POST revert (If-Match как PUT) |
| Trash | `/trash` | trashed-заметки, restore (unset deleted → PUT), empty (удаление локально+сервер: PUT deleted=true уже есть; purge — API нет → hide-only, M3) |
| Теги/Папки | `/tags` `/folders` | CRUD tag/folder items (kind=tag/folder, тело `{"name","index"}`), переименование = re-seal, порядок `index`, drag-n-drop заметок в папки (openMeta.folderOpenId), счётчики |
| Settings | `/settings` | тема light/dark/**AMOLED** (AMOLED = `Color(0xFF000000)` surface), font size, line length, preview-строки в списке, device name, sync-статус/курсор, выход |

Publish — заглушки нет вообще (M3). Internal links `pn://` — подсветка в редакторе, тап → открытие заметки (низкий приоритет, если время есть).

## 7. Auth-поток

`POST /api/auth/login {email,password,device_name}` → access(15m)/refresh(7d). Dio interceptor: 401 → refresh (family rotation: брать новый refresh если пришёл) → повтор запроса 1 раз → неудача → экран Lock. MK не участвует в login (сервер проверяет пароль сам, §1); unlock отдельный (пароль не хранится, MK → secure storage). Все вызовы pncore crypto/merge — в `compute()`/isolate (Argon2 блокирует UI; seal 1МБ-заметки допустим в UI, но заморозка: crypto всегда в isolate-воркере `CryptoIsolate`).

## 8. Тест-план (приемочные бары)

| Бар | Где | Критерий |
|---|---|---|
| **T1 векторы** | `pn-core/dart`: `dart test test/vectors_test.dart` | все **15** merge-*.json: deep-equal `expected` (text, meta, flags). `mk.json`: hex MK побайтово. Путь к векторам: `File('../vectors/...')` относительно `pn-core/dart/` (D1), плюс env-override `PN_VECTORS_DIR` |
| **T2 crypto-interop** | pncore-dart `test/xinterop_test.dart` | py-запечатанные envelope-фикстуры (`fixtures/seal_py.json`, из pncore-py) → unseal в Dart == ожидаемый plaintext; Dart-seal → unseal (self); golden: структура wrappedDEK 96B, version byte. Байт-идентичность plaintext/meta, не envelope (nonce случайны). Расширение фикстур — `pn-core/py/gen_dart_fixtures.py` (один скрипт, результат коммитится) |
| **T3 difflib golden** | `sequence_matcher_test.dart` | opcode-списки на 20 пар токенов == py-golden JSON (сгенерировать из py один раз) |
| **T4 sync** | pncore-dart `sync_test.dart` | fake-Transport по сценариям sync.py-тестов: 409-merge, insert-409-exists, pull-dirty, идемпотентность курсора |
| **T5 widget smoke** | `client/test/` | pumpapp: login→(mock unlock)→список создаёт заметку в drift (NativeDatabase.memory), FTS-поиск находит, sort/pin, trash/restore, тема AMOLED переключается |
| **T6 build** | CI/локально | `cd client && flutter pub get && dart analyze --fatal-infos && flutter test && flutter build apk --debug` → exit 0. pncore: `dart analyze --fatal-infos && dart test` exit 0 |

Порядок для Кодера: T1/T2/T3 зелёные **до** первой строчки UI (крипто-мердж — фундамент).

## 9. Чеклист по файлам (Кодер, порядок сверху вниз)

**pn-core/dart** (этап A — крипто/merge/sync, T1–T4):
1. `pn-core/dart/pubspec.yaml` — §5 pncore
2. `pn-core/dart/lib/src/chacha_port.dart` — ChaCha20 quarter/block (или re-export pointycastle engine, если совпадает контр-обработка)
3. `pn-core/dart/lib/src/xchacha.dart` — HChaCha20 + XChaCha20-Poly1305 seal/open (D2) + golden-тест
4. `pn-core/dart/lib/src/hkdf.dart` — HKDF-SHA256
5. `pn-core/dart/lib/src/crypto.dart` — §2.1 таблица, все функции
6. `pn-core/dart/lib/src/sequence_matcher.dart` — порт difflib (D4)
7. `pn-core/dart/lib/src/merge.dart` — §2.2
8. `pn-core/dart/lib/src/ulid.dart` — §2.3
9. `pn-core/dart/lib/src/sync.dart` — §2.4 + `Transport`-абстракция, `http_transport.dart`
10. `pn-core/dart/lib/pncore.dart` — экспорт
11. `pn-core/dart/test/vectors_test.dart`, `xinterop_test.dart`, `sequence_matcher_test.dart`, `sync_test.dart`; `pn-core/py/gen_dart_fixtures.py` (создать, сгенерить `pn-core/dart/test/fixtures/seal_py.json`)

**client** (этап B — UI; сначала D6-регенерация scaffold):
12. удалить `client/{lib,test,pubspec.yaml,pubspec.lock,README.md,analysis_options.yaml}`; `flutter create --org ru.mytolm --project-name personalnotes --platforms android .` в `client/`; `android/app/build.gradle.kts`: `minSdk=24, targetSdk=35, compileSdk=35`; `AndroidManifest.xml`: `INTERNET`, `POST_NOTIFICATIONS` (WorkManager)
13. `client/pubspec.yaml` — §5 + `pncore: path`
14. `client/lib/main.dart` — провайдеры, тема, локализации, маршруты
15. `client/lib/db/database.dart` + `schema.dart` — §3 + миграция v1; `client/lib/db/dao.dart` — upsert+FTS-перестройка в txn, поиск, dirty-выборка
16. `client/lib/crypto/session.dart` — MK в secure storage, `CryptoIsolate`
17. `client/lib/api/client.dart` — Dio + refresh interceptor; `api/models.dart`
18. `client/lib/sync/orchestrator.dart` — §4 поверх pncore SyncClient (drift-backed Store реализация хранилища pncore); background entrypoint для workmanager
19. `client/lib/state/` — `notes_provider.dart`, `tags_provider.dart`, `folders_provider.dart`, `search_provider.dart`, `settings_provider.dart`, `auth_provider.dart`
20. `client/lib/ui/screens/login_screen.dart`, `unlock_screen.dart` (spinner D3)
21. `client/lib/ui/shell.dart` — NavigationRail 3-pane (D5 breakpoint 600dp)
22. `client/lib/ui/screens/notes_list.dart` — поиск/фильтры/сортировки/pin/свайпы
23. `client/lib/ui/screens/editor_screen.dart` — re_editor + preview + checkbox
24. `client/lib/ui/screens/history_screen.dart`, `trash_screen.dart`, `tags_screen.dart`, `folders_screen.dart`, `settings_screen.dart` (AMOLED)
25. `client/lib/ui/widgets/` — tag_chips, folder_tree, conflict_banner (flags.textConflict)
26. `client/test/` — smoke-тесты T5; `tool/check.sh` — T6

**Запреты:** не трогать `pn-core/py`, `pn-core/vectors` (кроме коммита новых fixtures), `docs/*` кроме этого файла; publish/UI-заглушки publish не делать; git-коммит — не обязанность дизайнера.
