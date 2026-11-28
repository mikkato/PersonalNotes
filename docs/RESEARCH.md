# PersonalNotes — исследование перед ТЗ (2026-11-28)

Рой из 4 исследователей: функциональный базис Simplenote / движок синхронизации / стек клиентов / стек сервера.

---

## 1. Simplenote как спецификация

**Важный контекст:** Simplenote с 2026 в maintenance mode («no new features»), клиенты не обновлялись с конца 2024, платных фич нет вообще (Sustainer отменён в 2024). Это окно для аналога — пользователи уже ищут замену.

### Обязательный MVP (без этого «не Simplenote»)
- Заметки = чистый текст/Markdown, заголовок = первая строка
- Теги (не папки), без лимита на заметку; переименование, сортировка тегов
- Pinned; мгновенный поиск (в т.ч. по нескольким тегам); 6 сортировок (modified/created/name × asc/desc)
- История версий каждой заметки + откат (откат синхронизируется); Trash с восстановлением
- Sync «без кнопки sync»: realtime + offline-кэш
- Markdown per-note; checklists `- [ ]`; internal links между заметками
- Publish to web (read-only URL); share по email (collaboration)
- Passcode/biometric lock; экспорт/импорт JSON, TXT/MD, ENEX

### Parity
- Платформы оригинала: iOS/Android/macOS/Windows/Linux(Electron)/Web; виджеты, share sheet, publish на WordPress.com
- Настройки редактора: font size, line length, preview-строки, темы (light/dark/AMOLED)
- WYSIWYG-markdown (2025–2026), MCP-сервер для LLM (2026)

### Протокол синхронизации оригинала (референс-дизайн)
- Simperium: persistent WebSocket + OT + версионирование; два bucket'а: `notes` и `tags` (теги — отдельные docs)
- HTTP: index + long-poll изменений с курсором `cv`; изменения — diff-match-patch; `syncnum`/`version`
- История: ~60 revisions + архивация каждого 10-го; серверная часть Simperium ЗАКРЫТА (открыты только протокол и MIT-клиенты)

### Боли оригинала = возможности аналога
1. Нет вложений (жалоба №1) 2. Нет E2EE/2FA (инциент авг 2024 — чужие заметки в web) 3. Нет папок/bulk-операций 4. Заголовок = первая строка 5. Нет find-and-replace на мобильных 6. Обязательный аккаунт, магический код иногда не приходит (рейтинг Android 3.6★) 7. Нет self-hosting 8. Развитие остановлено

---

## 2. Движок синхронизации

| Вариант | Вердикт |
|---|---|
| Simperium/Realtime | Эталонный дизайн (ghost + version + diff + broadcast), но сервер закрыт — писать свой |
| Yjs/yrs | Лучший CRDT если понадобится realtime-коллаборация: 23K★, официальный Rust-порт yrs, Hocuspocus-сервер (MIT) |
| Automerge | Тяжелее для длинных текстов, нет Kotlin-привязок — нет |
| Loro | Быстрый но молодой, экосистема не готова — рано |
| PowerSync / ElectricSQL | Избыточны (Postgres-инфраструктура ради заметок) |
| CouchDB/PouchDB | Зрелые, но громоздкие; Couchbase Lite — BSL лицензия, исключить |
| RxDB replication | Хорош как ФОРМАТ собственного простого pull/push-протокола |

**Рекомендация:**
- **MVP**: last-write-wins + серверный oplog с монотонным курсором (replica идеи Simperium, но сервер «тупой» — хранит версии, не мёржит). Pull `changes?cursor=N` + push с `If-Match: base_version`; конфликт 409 → 3-way merge на клиенте: tags = union, content = word-diff merge (diff-match-patch). Push-уведомления — SSE.
- **v2 (collaboration)**: content заметки → Yjs doc (yrs через UniFFI на Android/desktop, JS на web), Hocuspocus поверх.
- **E2EE**: закладывается сразу — тело заметки AES-GCM/XChaCha20 (per-note DEK, master key из Argon2id), метаданные (теги, даты, pinned) открытые; поиск ТОЛЬКО клиентский (SQLite FTS5 / web: wa-sqlite или MiniSearch). Сервер и admin-консоль видят метаданные, не контент.

## 3. Стект клиентов

**Рекомендация: Flutter** — одна кодовая база Android + Windows + macOS + Linux.
- Desktop стабилен и финансируется (Canonical — strategic steward desktop; Flutter 3.44–3.50: Impeller по умолчанию, native interop)
- Markdown-редакторы: re_editor / code_forge (длинные тексты), livemd_flutter (live-preview в стиле Obsidian), appflowy-editor (WYSIWYG)
- drift (SQLite на всех платформах), workmanager (AndroidX-обёртка), flutter_local_notifications (5 платформ), system_tray/launch_at_startup, age/libsodium для E2EE
- RAM desktop ~180 МБ vs 260 (KMP) / 450 (Electron); APK ~25–35 МБ

**Запасной: Kotlin Multiplatform + Compose Multiplatform** — лучший Android-UX, эталонная shared-логика (SQLDelight/Ktor), но markdown-редакторы = DIY вокруг BasicTextField, JVM-дистрибутивы тяжелее.

Отсеяно: RN+Electron (две кодовые базы, Linux нет, RAM), Tauri Mobile (незрел для Android-фона), нативные (3 базы для solo-dev).
Твоя среда (Arch + JDK21 + Android SDK) совместима с обоими; CI — GitHub Actions матрица ubuntu/windows/macos/android.

## 4. Стект сервера

**Рекомендация: Django 5 + DRF + SQLite(WAL) + Caddy + Docker (один образ + volume, модель Memos).**
- Django admin = готовая admin-консоль (пользователи, device-токены, заметки, инвайты) — день работы вместо недель; опционально django-admin-react для современного UI
- Auth: Argon2id, JWT access 15м + refresh 7д с family rotation (RFC 9700), device tokens/PAT с отзывом из админки, TOTP 2FA позже
- Sync API: append-only таблица `changes` (global seq per user) в той же транзакции; `GET /sync/changes?cursor=`, `PUT /items/{id}` с `If-Match`; SSE `/events` для пинга (WS — только под будущую коллаборацию)
- Бэкапы: Litestream → S3 (point-in-time) — главный аргумент за SQLite для self-host
- Web-клиент: PWA (app-shell SW + IndexedDB + outbox-очередь мутаций)
- Лицензии: Joplin Server — Personal Use License (НЕ форкать; идею items+change-log копировать можно), Trilium/AGPL — только как референс архитектуры. Свой код — MIT/Apache.

### Эскиз API
```
POST /api/auth/login            → access(15м) + refresh(7д, rotation)
GET  /api/sync/changes?cursor=  → {items:[...], next_cursor}
PUT  /api/items/{id}            If-Match: seq → 200 {seq} | 409 {conflict}
POST /api/items                 (id = ULID с клиента)
GET  /api/events                SSE → клиент дёргает changes
POST /api/devices               именованные device-токены, отзыв из админки
```

### Риски
1. SQLite WAL + несколько gunicorn-воркеров → SQLITE_BUSY: один воркер + потоки
2. Переезд SQLite→Postgres закладывать миграциями с дня 1 (driver-слой как у Memos)
3. LWW без истории версий = тихая потеря данных — таблица revisions с первого дня
4. Refresh-rotation гонки на мобильном → grace-window 30 с
5. SSE режется Android battery-saver → WorkManager poll-fallback (cursor-feed позволяет)
6. Admin-консоль наружу только с 2FA/VPN

---

## Ключевые источники
- simplenote.com/help · github.com/Automattic/simplenote-{android,macos,electron,ios} · simperium.com/docs
- Simpler: Simperium-клиенты MIT (github.com/Simperium) · simplenotepy docs · SimpleNote-API v2.1 PDF
- Yjs: github.com/yjs, y-crdt, Hocuspocus (ueberdosis), y-sweet · loro.dev/docs/performance
- Flutter: flutter.dev/blog (3.44/3.47/3.50), pub.dev: re_editor, livemd_flutter, drift, workmanager, sodium_libs, rage
- KMP: kotlinlang.org supported-platforms, JetBrains/compose-multiplatform, outsync, kodium
- Сервер: usememos.com (single-binary модель), docs.triliumnotes.org (sync), joplinapp.org architecture + LICENSE, litestream.io, OWASP Password Storage Cheat Sheet, RFC 9700
- E2EE+поиск: Joplin E2EE практика, client-side FTS паттерн
