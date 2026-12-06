# Ревизия архитектуры: PersonalNotes без сервера, синк через файл на Яндекс.Диске

Дата: 2026-12-06. Основа: main@66ff89b (RE2026). Три линии разведки: карта удалений,
дизайн sync-модели, исследование Yandex Disk API (часть — доки, часть требует live-теста).

Решение: **удаляем self-hosted Django-бэкенд полностью**. Транспорт синхронизации —
один E2EE-файл-контейнер в корне личного Яндекс.Диска пользователя. Офлайн-режим,
крипто-конверты, 3-way merge и локальные БД остаются.

---

## 1. Карта удалений (что режем)

### Удаляется целиком
| Путь | Что | Обоснование |
|---|---|---|
| `server/` (весь, ~1900 строк) | 26 маршрутов `/api/*`: auth/JWT/PAT, items CRUD + If-Match, ItemRevision, publish, SSE, devices, recovery-kit enroll/rotate/reset, admin, инвайты | Нет аккаунтов → нет sessions/cursor/seq/publish/push. Семантику 409-merge закрывает pn-core merge на клиенте |
| `server/tests/*`, CI job `server` | 7 файлов тестов backend | Тестировать нечего; ожидания протокола (409-контент, tombstones) перенести в спеку файлового протокола |
| `server/Dockerfile`, `docker-compose.yml`, `docker-entrypoint.sh`, `litestream.yml.example`, `.env.example` | деплой/бэкап | Некуда деплоить |
| `deploy/nginx-jin.conf` | L7 на jin.mytolm.ru → сервер | Сервера нет |
| `pn-core/py/e2e_selftest.py`, `pncore/tests/test_e2e_live.py` | поднимают Django runserver | Live-сценарии переезжают на FakeDisk |

### Точки связки клиентов (ПЕРЕПИСАТЬ/УДАЛИТЬ построчно)
Flutter:
- `lib/api/client.dart` (весь) — Dio `/api/*`: refresh-401, login/register, kitStatus/recoveryReset/kitRotate, revisions/revert → УДАЛИТЬ; вместо него DiskSession (OAuth Диска).
- `lib/state/api_provider.dart` — провайдеры HTTP + mountAuth/loginProbe → ПЕРЕПИСАТЬ под disk-сессию; callers: login_screen.dart:306, unlock_screen.dart:139.
- `lib/state/migration.dart` (migrateServer) + диалог migrate в settings_screen.dart:234-284,639-676 → УДАЛИТЬ (переезд между серверами — фича сервера).
- `lib/sync/ping.dart` → ПЕРЕПИСАТЬ (проба = GET/HEAD файла Диска) или убрать tile.
- `lib/sync/io_transport.dart` → заменяется `DiskTransport` (реализация существующего `abstract class Transport`, pn-core/dart/lib/src/sync.dart:22-27).
- `lib/sync/orchestrator.dart:85-90,152-170,272-297,566-620` — transportFactory→DiskTransport, маппинг 401/403/409 Диска, WorkManager читает disk-конфиг вместо `server_url`.
- `lib/crypto/session.dart:169-190` (ensureAccessToken → /api/auth/refresh) → УДАЛИТЬ; MK-сессия (Keystore) остаётся.
- `lib/state/providers.dart:30` serverUrlProvider → disk_file конфигурация (meta-ключ drift).
- История версий (`history_screen.dart` + client.dart revisions/revert): серверный ItemRevision — единственный источник версий → фича умирает ИЛИ локальные снапшоты в drift (решение за пользователем).

PWA:
- `src/lib/api.ts` (весь fetchImpl `/api/*`) → YandexDiskApi (см. §3) или WebDAV.
- `src/lib/session.ts` createSession(login/register) → OAuth + разблокировка MK; register/инвайты УДАЛИТЬ; logout = локальный wipe.
- `src/lib/sync.ts` — транспортные вызовы (createItem/putItem/changes) → snapshot-цикл; merge-порт остаётся.
- `src/components/LoginPanel.ts` → форма «токен Диска + пароль MK».
- Polling (`createSyncRetry`) остаётся — у Диска push нет, SSE и так был выключен везде.

MCP:
- `pnmcp/client.py` — SyncClient поверх disk-транспорта pncore; scope-гейт и cache.py остаются.
- `pnmcp/tools.py:217-262` publish/unpublish → УДАЛИТЬ (фича мерла), scope `publish` тоже.
- `pnmcp/config.py` — PAT `pn_*`/JWT → OAuth-токен или app-пароль Диска + путь к файлу.

### Остаётся без изменений
- pn-core crypto/merge/kit/vectors (py+dart), xinterop-тесты — от транспорта не зависят.
- SyncClient state-машина (dirty/ghosts/merge_open_meta/ghost_persister) — остаётся, меняется только сетевой слой.
- Flutter drift-схема, storage, все UI-экраны (кроме точек выше), биометрия, экспорт ENEX.
- OTA-обновления (update_service.dart, GitHub Releases) — не сервер.
- LLM-стек (прямые вызовы эндпоинта пользователя).
- pwa: crypto.ts, merge.ts, store.ts, autosave/search/keymap/theme.
- CI jobs pncore-py/pncore-dart/mcp/flutter/pwa, hygiene.yml, dependabot.

### Тесты
- УДАЛИТЬ: server/tests/*, test_e2e_live/e2e_selftest, migrateServer-тесты (field_settings_test.dart:316-358), kit-status/recovery-reset тесты, test_tools_publish.py, register/invite-тесты pwa (login.test.ts:65-82, session.test.ts:79-121).
- ПЕРЕПИСАТЬ фейки `/api/*` → FakeDisk (чтение/запись JSON-контейнера + ETag-конфликт): pncore test_sync/test_sync_perf/test_export, mcp conftest FakeServer, pwa sync.test.ts (409-ветки → ETag-конфликт), ~10 flutter-тестов с инъективным Transport (паттерн сохраняется, маршруты фейка меняются).
- Не трогать: crypto/merge/kit/vectors/xinterop, pwa crypto/merge/autosave/search, flutter llm_*/export/biometric/offline.

---

## 2. Модель синхронизации: snapshot-контейнер

### Формат файла `PersonalNotes.pnote` (корень Диска)
Байт = XChaCha20-Poly1305(MK, AAD="pnvault/v1") поверх JSON:
```
{ header: {schema:1, snapshotId:ULID, prevSnapshotId, device, counter, itemsCount, builtAt},
  items: [{id, kind, openMeta, version, updatedAt, body:<per-item seal_note b64>, tomb:null|{...}}],
  tombstones: [{id, deletedAt, deletedBy, ttlExpiry}] }
```
- Один внешний AEAD = целостность контейнера + SHA-256 ciphertext'а как маркер версии
  (не полагаемся на ETag Яндекса).
- Тело — список per-item конвертов (merge/crypto/ghosts переиспользуются 1-в-1; плохой
  item не ломает vault; per-item AAD=id — конверт нельзя переставить).
- Бюджет MVP: контейнер ≤ ~8 МБ (b64+JSON ≈1.4x), предупреждение на 20 МБ. Фаза 2 —
  манифест + segments/*.pnseg ≤4 МБ, PUT только dirty-сегментов.

### Цикл syncDisk()
1. GET `/resources/download` → скачать; хеш == remoteBaseHash и нет dirty → выход.
2. SNAPSHOT-PULL: для каждого remote-item — ветки как в текущем pull (нет локально →
   применить+ghost; not-dirty → применить; dirty → 3-way merge = существующий
   `_mergeWithServer(fullRemote=true)`).
3. BUILD: снапшот = всё локальное после merge; prevSnapshotId=remote, counter+1.
4. PUT целиком; перед PUT — pendingPut(snapshotId, baseHash) в локальную БД
   (crash-safe: после краша remote-хеш == pendingPut → доаквитить без merge).
5. POST-CONDITION: повторный GET/HEAD; хеш != нашего → нас перезаписали →
   exp-backoff+jitter (1s..60s), ≤2 повтора (MAX_FILE_RETRIES), иначе report.lostUpdate,
   всё остаётся dirty.
6. ACK: ghost := залитое, dirty=false, remoteBaseHash := наш хеш.
cursor умирает; version/syncedVersion — мёртвые поля wire-совместимости.

### Tombstones (журнал удалений живёт в контейнере)
- Удаление → tombstone{deletedAt, deletedBy} в контейнер.
- Pull-merge: remote-tombstone vs локальный not-dirty (ghost старше deletedAt) →
  удаление побеждает; локальная правка dirty с updatedAt > deletedAt → легальная
  resurrection + conflicted-бейдж (порт RE2026 H4: неакканутая правка поверх tombstone
  сохраняется); tombstone vs tombstone → больший deletedAt.
- TTL 90 дней → purge; проспавший TTL офлайн-редактор пересоздаёт заметку (осознанно,
  как текущий серверный purge).
- LWW по wall-clock — риск рассинхрона часов: monotonic+device_id tiebreak для deletedAt.

### Главные риски
- Нет нативного If-Match → lost-update gacha закрывается только post-condition
  сверкой; debounce автосина 30-60 с, single-writer эвристика.
- Полный перезапись на каждый push → линейный трафик; MVP-лимит корпуса.
- `/revisions` Яндекса без SLA → хранить last K хороших снапшотов локально до подтверждения.
- Переходный период: микс старых (сервер) и новых (disk) клиентов → атомарный cut-over
  по всем устройствам (миграция: полный pull cursor=0 → tombstones → снапшот v1 → PUT →
  маркер migratedFrom; bridge server→disk exporter опционален).
- openMeta plaintext + метаданные файла (имя/размер/mtime) видны Яндексу — как и раньше
  на сервере; зафиксировать в threat model.

---

## 3. Яндекс.Диск как транспорт (по официальной документации)

Подтверждено доками (yandex.ru/dev/yandex-360/disk/rest):
- Хост `cloud-api.yandex.net/v1/disk/...`; авторизация `Authorization: OAuth <token>`.
- OAuth-приложение регистрируется на oauth.yandex.ru; скоупы: `cloud_api:disk.write`,
  `cloud_api:disk.read`, `cloud_api:disk.info`, `cloud_api:disk.app_folder`
  (можно жить в папке приложения вместо корня).
- Загрузка ДВУХСТАДИЙНАЯ: GET `/resources/upload?path=..&overwrite=true` → `href`
  загрузчика → PUT/POST туда тела. Имя файла ≤255 симв., 413 при превышении лимита
  размера (лимит зависит от тарифа Яндекс 360). `overwrite=true` удаляет старый файл и
  пишет новый — это НЕ атомарная CAS-запись.
- Скачивание: GET `/resources/download?path=..` → `href` (скачивание с тем же OAuth-токеном).
- Мета `/resources` (GET) отдаёт JSON: `modified`, `size`, `md5`(?), `custom_properties`
  — кастомные свойства можно писать (meta-add) → туда можно класть наш sha256 снапшота.
- WebDAV `webdav.yandex.ru` (HTTPS, Basic с app-паролем или OAuth): PROPFIND, PUT, GET;
  GET отдаёт заголовок `Etag:` (= MD5 файла), PUT принимает `Destination`-заголовки
  данных (`Content-Length`, `Etag: md5`, `Sha256`) — но это проверка целостности,
  НЕ условная запись.

НЕ подтверждено доками — требует live-теста (маркер ⚠):
- ⚠ Принимает ли загрузчик `If-Match`/условный PUT (412) — в REST API явного
  optimistic locking нет; webdav-`Etag` на GET есть, поддержка If-Match на PUT — ⚠.
- ⚠ CORS: пустят ли браузер (PWA) напрямую cloud-api.yandex.net / webdav.yandex.ru
  с `Authorization`-заголовком. Исторически сторонние JS-библиотеки для Disk API
  работают только с сервера → вероятен блокировщик; обходные пути: (a) прокси-слой
  на PWA-хостинге (крошечный reverse-proxy — НЕ сервер приложения, просто CORS-relay),
  (b) OAuth redirect + токен, (c) для MVP PWA работает только как локальный офлайн +
  экспорт/импорт. Живой тест обязателен до выбора пути.
- ⚠ Поведение при конкурентной записи двумя клиентами (overwrite=true vs конфликтная
  копия «(конфликтующая копия)» — у клиентского синка Яндекса такие копии есть; у API
  overwrite=true просто перетирает).
- ⚠ Rate limit (известное негласное ограничение ~300 запросов на метод в час),
  срок жизни OAuth-токенов (implicit `response_type=token` — долгоживущий; code flow с
  refresh), app-пароли для WebDAV.

### Рекомендуемый контракт записи (с учётом «нет CAS»)
```
sync():
  remote = GET download → sha256(ciphertext)      # базовый хеш
  если remote == base и нет dirty → idle
  merged = pull_merge(remote)
  new = build(merged)
  # CAS имитируем read-before-write + post-check:
  cur = GET meta/md5 (или download если нужен надёжный хеш)
  если cur != base → конфликт → re-merge, не пищем вслепую
  PUT upload (overwrite=true) тела new
  post-condition: GET meta → md5/sha == new ? нет → backoff+jitter → повтор (≤2)
  ack: base := sha(new)
```
Хеш-маркер дублируем в `custom_properties` файла (meta-add) — md5 у WebDAV-ответа есть,
но sha256 контейнера надёжнее и независим от Яндекса.
Приоритет live-теста: проверить If-Match на upload-href и WebDAV PUT — если работает,
контракт упрощается до GET-ETag → PUT If-Match → 412-пере-мердж.

### Клиенты
- Flutter/pncore-dart: `DiskTransport implements Transport` (OAuth Bearer, двухстадийный
  upload, meta-md5). PKCE для нативного входа — ⚠ не подтверждена доками, fallback:
  встроенный WebView oauth.yandex.ru authorize + ручной paste токена (как было у PAT).
- PWA: до live-теста CORS закладываем минимальный CORS-relay (nginx-локация на
  jin.mytolm.ru, только 4 URL-шаблона Disk API) — это конфиг, а не сервер приложения.
- MCP/CLI (Python): app-пароль Диска (Basic, WebDAV) или OAuth-токен в конфиге —
  неинтерактивный путь без браузера.
- Android SAF/контент-провайдер нативного приложения Яндекс.Диска: ⚠ не подтверждено —
  НЕ проектируем на этом, REST-путь основной.

---

## 4. План внедрения (порядок коммитов)

1. **live-тест Яндекса** (python-скрипт, app-пароль + OAuth-токен mytolm): md5/etag,
   If-Match на upload и webdav, конфликт копий, rate limit, CORS с браузера. Результат
   фиксировать здесь же.
2. pncore/py + dart: формат контейнера (`container.py/dart`: build/parse/validate schema),
   DiskTransport + snapshot-цикл, FakeDisk-тесты. merge/crypto не трогаем.
3. Удаление: server/, deploy/nginx-jin.conf, CI job server, серверные e2e.
4. Flutter: DiskSession/OAuth-вход, DiskTransport в orchestrator/WorkManager, удаление
   api/client.dart, migration, kit-серверных веток; переписать flutter-фейки.
5. PWA: YandexDiskApi (или relay), session/LoginPanel под OAuth+MK, sync.ts snapshot-цикл,
   переписать sync/session/login тесты.
6. MCP: config под disk-креды, client через DiskTransport, удалить publish.
7. Миграция v1.8.x → disk: cut-over-путь (pull cursor=0 → контейнер v1 → маркер),
   экспорт-фолбэк; релиз v1.9.0 с предупреждением «синк через Яндекс.Диск».

## Решения пользователя (2026-12-06)
0. **Live-контракт проверен 2026-12-06 (18/18 PASS против живого Диска):**
   путь — `app:/PersonalNotes.pnote` (со СЛЭШЕМ: `app:` без `/` →
   DiskPathFormatError; префикс `app:`/`disk:` для PUT обязателен);
   custom_properties пишутся только PATCH `/resources/?path=` + JSON-тело
   (POST modification-properties/properties → 405); download/upload href
   302-редиректят на mds.storage.yandex.net — follow redirects;
   overwrite=true перезаписывает без конфликтных копий; битый токен → 401;
   30 meta-запросов без 429; `/resources/revisions` на app:/ не работает
   (400) — история на Яндексе недоступна, что подтверждает «история умирает».
1. История версий заметок УМИРАЕТ (ItemRevision не портируем, history_screen удаляется).
2. Файл лежит в ПАПКЕ ПРИЛОЖЕНИЯ: `app:PersonalNotes/PersonalNotes.pnote`
   (скоуп cloud_api:disk.app_folder, в корень Диска не лезем).
3. PWA УДАЛЯЕТСЯ целиком вместе с сервером (jin.mytolm.ru сервер будет снят;
   CORS-relay не делаем). Клиенты: Flutter + pncore CLI + MCP.
