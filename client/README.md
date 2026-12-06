# PersonalNotes — клиент (Flutter)

E2EE-заметки. Синхронизация — через ОДИН контейнерный файл
`PersonalNotes.pnote` в папке приложения на Яндекс.Диске
(`app:/PersonalNotes.pnote`). Сервера больше нет: клиенты = это приложение,
`pn-core` CLI и MCP-сервер.

## Первый запуск / авторизация Яндекс.Диска

1. Получить OAuth-токен для приложения с client_id
   `78d46263e5da40088e449bfaa428d073` со скоупами:
   `cloud_api:disk.write cloud_api:disk.read cloud_api:disk.info cloud_api:disk.app_folder`.
   Простейший путь (implicit flow) — открыть в залогиненном браузере:

   ```
   https://oauth.yandex.ru/authorize?response_type=token&client_id=78d46263e5da40088e449bfaa428d073
   ```

   Токен придёт в фрагменте URL (`#access_token=...`).
2. В приложении: «Разблокировка» → «Первый запуск»: e-mail (или любое имя
   аккаунта — он соль ключа), мастер-пароль, токен Яндекс.Диска.
   Внимание: аккаунт+пароль восстановить невозможно, ключ выводится из них.
3. Приложение само создаст контейнер в папке приложения и будет синкать его
   при каждом цикле. Путь контейнера настраивается в настройках
   (`YADISK_PATH` в CLI/MCP; по умолчанию `app:/PersonalNotes.pnote`).

## Контракт с API (проверен live 2026-12-06)

- путь обязан быть `app:/...` или `disk:/...` (без префикса/слэша —
  `DiskPathFormatError`);
- загрузка: `GET /resources/upload?overwrite=true` → `PUT` на одноразовый
  href; скачивание: `GET /resources/download` → GET href; href'ы
  302-редиректят на mds.storage.yandex.net — follow redirects;
- маркер версии контейнера — sha256 шифртекста в custom_properties (`pnsha`),
  пишется `PATCH /resources/?path=` + JSON-тело (иные методы → 405);
- CAS у Яндекса нет — конкуренция решается на уровне клиента
  (read-before-write + post-condition + ретраи, `pncore/disk.py`).

Подробности формата и цикла синка: `docs/disk-sync-revision.md`.
