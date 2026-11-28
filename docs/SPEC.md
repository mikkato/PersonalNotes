# PersonalNotes — Техническое задание v1.0
Дата: 2026-11-28. Статус: утверждено владельцем (mikkato). Лицензия: закрытая, только для себя.

## 0. Принятые решения (владельцем)
| # | Вопрос | Решение |
|---|---|---|
| 1 | E2EE | **Сразу**, с первого дня |
| 2 | Пользователи | Мультиюзер + инвайты (открытой регистрации нет) |
| 3 | Вложения | Нет. Только текст |
| 4 | Collaboration между юзерами | Нет |
| 5 | Папки | Да — папки + теги (превосходство над оригиналом) |
| 6 | Хостинг | Сервер home-lab, домен `jin.mytolm.ru` (edge 109.230.160.53). Сейчас там joplin → PersonalNotes его замещает |
| 7 | iOS | Нет |
| 8 | Web-клиент | Отдельная PWA (не Flutter Web) |
| 9 | Монетизация | Только для себя |
| 10 | Доступ агентов/LLM | Да — MCP-сервер + PAT-токены |

## 1. Концепция
Self-hosted сервис текстовых заметок — функциональный аналог Simplenote + папки + E2EE.
Компоненты:
1. **Сервер**: Django 5 + DRF; web-админка; sync API; SSE. Один Docker-образ.
2. **PWA-клиент** (браузер): свой фронт TS, offline-first.
3. **Flutter-клиент**: Android + Windows + macOS + Linux из одной кодовой базы.
4. **MCP-сервер** для агентов (отдельная тонкая обёртка над API).

## 2. Функциональные требования

### 2.1 Заметки (аналог Simplenote)
- Чистый текст + Markdown per-note (флаг, синхронизируется). Заголовок = первая строка.
- Теги: много на заметку, переименование, ручной порядок (`index`), фильтр по нескольким тегам.
- Папки (наше расширение): древовидные, 1 папка на заметку + «без папки»; drag-n-drop; счётчики.
- Pinned; 6 сортировок (modified/created/alphabetical × asc/desc).
- Мгновенный поиск по содержимому и тегам (клиентский FTS — см. E2EE), подсветка.
- История версий: ревизия на каждое сохранение-синк, окно 100 ревизий + архив каждого 10-го до 1000; просмотр, откат (откат = новое изменение, синхронизируется).
- Trash: мягкое удаление, восстановление, очистка.
- Checklists `- [ ]` (тап/клик = чекбокс), internal links `pn://<id>` → при publish конвертируются в публичные URL.
- Publish to web: публичная read-only страница `/p/<slug>/` (рендер markdown, без права редактирования), unpublish.
- Экспорт: JSON (полный, со всеми ревизиями), Markdown-файлы, ENEX. Импорт JSON/MD/ENEX/TXT.
- Настройки редактора: font size, line length, preview-строки в списке, темы light/dark/AMOLED.

### 2.2 Синхронизация
- «Без кнопки sync»: фоновый pull+push; SSE-пинг при онлайне, WorkManager-опрос как fallback (Android battery-saver).
- Offline-first: полная локальная копия (SQLite), очередь исходящих (outbox) с幂等 idempotency-key.
- Конфликты: сервер не мёржит (E2EE!). Клиент при 409 делает 3-way merge от ghost:
  теги/папка — union/LWW-флаги; контент — word-diff merge (diff-match-patch), неразрешимое → сохранить обе ветви как конфликтную копию-заметку (как в Standard Notes).
- Каждое устройство именовано, отзыв из админки.

### 2.3 E2EE (прозрачный сервер)
- Master key: Argon2id(пароль + salt c сервера). На сервере хранится только verifier. Никакой серверной восстановимости контента: восстановление — только recovery kit (генерируется при регистрации: master key в age-файле + 12 recovery-кодов, как Joplin/Standard Notes).
- Per-note DEK (случайный 256-бит) шифрует тело: XChaCha20-Poly1305 (libsodium). DEK оборачивается master-ключом (keywrapped DEK хранится в шифрованном метадате заметки).
- Разделение: **открытые метаданные** (id, created/updated, deleted, pinned, publish-флаг, folder_id, шифротекст тела, wrapped DEK) — по ним сервер фильтрует/сортирует и работает админка; **шифруется** — тело, теги, заголовок (заголовок шифруем — иначе утечка; поиск клиентский).
- Поиск: только клиентский — SQLite FTS5 (Flutter/desktop/Android), PWA: wa-sqlite в IndexedDB. Сервер поиска не делает никогда.
- Publish-страница: рендер идёт на клиенте? **Нет** — сервер не может. Решение: publish = клиент шлёт серверу «opub-обёртку»: расшифрованный HTML снимка, помеченный как published-revision (владелец сам публикует — сознательная утечка контента этой заметки, как в Simplenote). Unpublish стирает.

### 2.4 Мультиюзер
- Роли: `owner` (создан env-переменной при первом старте), `member`, `invited` (зарегистрирован по инвайту).
- Инвайты: owner генерит одноразовый код с TTL; регистрация только по коду.
- Заметки строго изолированы по user_id; общих нет.
- 2FA TOTP для owner + admins (админка под VPN/2FA).
- Ратейлимиты на login/register (django-ratelimit + caddy).

### 2.5 Админ-консоль (Django admin)
Пользователи, инвайты (создание/отзыв), device sessions (список, отзыв), заметки (метаданные без контента: размер, счётчики, флаги — контент не виден), published-страницы, сессии, аудит-лог (вход/выход/подозрительные попытки), feature-флаги. UI: django-admin + django-unfold для современного вида.

### 2.6 Агентам (MCP + API)
- PAT (personal access tokens) с scope'ами `read|write|publish`, срок жизни, отзыв в админке.
- MCP-сервер (отдельный контейнер, TS или Python): `list_notes, search_notes, get_note, create_note, update_note, trash_note, restore_note, list_tags, list_folders` + write-режим. Шифрование: MCP ходит через **тот же клиентский SDK** (core-модуль с локальным кэшем) — сервер по-прежнему слеп.
- OpenAPI-спека публикуется (только transport; контент не раскрыт).

## 3. Нефункциональные
- Целевой масштаб: ≤50 юзеров, ≤200k заметок, заметки до ~1 МБ. SQLite — ок; драйвер-слой (sqlite/postgres) с первого дня.
- Деплой: 1 контейнер + volume + Caddy (TLS, SSE passthrough). Бэкапы: Litestream → S3-совместимое (big-nas). Восстановление — документировано.
- SLA для себя: не критично; но никаких silent data loss — revisions + бэкапы обязательны.

## 4. Архитектура и стек
### Сервер
- Python 3.13, Django 5.x, DRF, SQLite(WAL)/Postgres driver-layer, argon2-password-hasher, pyotp, PyJWT, sse-starlette.
- Синхрон-модель (реплика идей Joplin/Trilium, свой код):
```
items(id ULID, user_id, kind∈{note,tag,folder}, open_meta jsonb-lite,
      cipher_body blob, wrapped_dek blob, seq BIGSERIAL-global, version,
      is_deleted, updated_at)
changes(user_id, seq monotonic, item_id, op)      -- append-only, в той же транзакции
revisions(item_id, version, cipher_body, wrapped_dek, created_at)
```
### API (эскиз)
```
POST /api/auth/register {invite_code, email, password, kdf_params, verifier}
POST /api/auth/login    → access 15м + refresh 7д (family rotation, grace 30с), device_name
GET  /api/sync/changes?cursor=&limit=200 → {items[], next_cursor}
PUT  /api/items/{id}  If-Match: version → 200 {version,seq} | 409 {server_state}
POST /api/items
POST /api/items/{id}/publish {snapshot_html} / DELETE …/publish
GET  /p/<slug>/        публичная страница (HTML-снимок)
GET  /api/events       SSE (Last-Event-ID)
/api/pat/*             PAT CRUD для агентов
/admin/*               Django admin (unfold)
```
### Клиенты
- **Flutter** (Dart): re_editor/livemd_flutter, drift (+FTS5), workmanager, flutter_local_notifications, system_tray, flutter_age/libsodium; общий Dart-модуль `pn-core`: sync-клиент, merge, crypto. Android: targetSdk 35.
- **PWA**: TS + Vite + vite-plugin-pwa; CodeMirror 6 (markdown) или CodeMirror + live-preview-плагин; wa-sqlite FTS5 в IndexedDB; outbox в IDB; crypto — libsodium-wrappers.
- Скрипты/агенты: Python-клиент поверх того же протокола (`pn-py`).

## 5. Инфраструктура (home-lab)
- Хост: 192.168.1.63 (llm-storage), рядом с унаследованным joplin-контейнером.
- Edge-конфиг (по регламенту skills/home-lab-network): строка `jin.mytolm.ru` в SNI-map уже есть → переключить upstream с :9445 (joplin) на новый контейнер (:9446); reload nginx на .13/.200/.63; certbot на .13 + cert-sync на .63 (whitelist в cert-export.sh обновить).
- Joplin остаётся до миграции (импорт jex/ENEX в PersonalNotes); потом стоп контейнера.
- Бэкап-сторона: Litestream → S3 на big-nas (192.168.1.64).

## 6. Вехи
- **M0 (неделя 1)**: репозиторий-монорепо (`server/ client/ pwa/ mcp/ docs/`), Docker, регистрация+login+инвайты+device tokens, items+changes+sync API без шифрования, тесты sync (property-based).
- **M1 (недели 2–3)**: E2EE-конверт (kdf/wrapped DEK/FTS), revisions+trash, merge-библиотека в `pn-core` (Dart+TS+Py — три реализации одного спека, общий cross-impl тест-сьют на векторах).
- **M2 (недели 3–5)**: Flutter-клиент MVP: список/редактор/поиск/теги/папки/pin/sort/offline; Android-first, desktop параллельно.
- **M3 (неделя 6)**: publish, экспорт/импорт (ENEX из joplin), MCP + PAT, PWA.
- **M4**: деплой на .63, переключение edge, бэкапы Litestream, миграция данных joplin, доедание багов.

## 7. Риски (митигации уже в дизайне)
- Merge при E2EE — сложная часть; вынесена в векторно-тестируемый `pn-core`.
- Заголовок в шифротексте → «untitled» до расшифровки: нормальный UX (как Standard Notes), кэш заголовков после первой загрузки.
- Publish = сознательная дешифровка заметки (accepted).
- Django+SQLite WAL: 1 воркер uvicorn + threads; busy_timeout.
- SSE vs Android battery-saver: WorkManager-poll-fallback заложен.

## 8. Что НЕ делаем (v1)
Вложения; realtime-совместное редактирование (Yjs — v2); iOS; открытый self-host для третьих лиц; серверный поиск/статистика контента; email-уведомления.
