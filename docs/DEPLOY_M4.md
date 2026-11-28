# Деплой PersonalNotes на homelab (M4) — пошаговый план

Нужна домашняя сеть (Pritunl). Все команды с этой машины при подключённом VPN; host .63 = llm-storage.

## 0. Предварительно (проверить доступность)
```bash
ping -n 1 192.168.1.63          # должен отвечать
ssh <user>@192.168.1.63         # если есть ssh; иначе через ваш способ администрирования
```

## 1. Код на .63
- git clone этого репо (или `git pull` если уже лежит рядом с joplin).
- `cd server && cp .env.example .env` (создать, если нет) и заполнить:
  - `PN_SECRET_KEY` — сгенерировать: `python -c "import secrets;print(secrets.token_urlsafe(64))"`
  - `PN_BOOTSTRAP_EMAIL` / `PN_BOOTSTRAP_PASSWORD` — владелец (создаётся при первом старте, роль owner).
- `docker compose up -d --build` → контейнер слушает `127.0.0.1:9446`.

## 2. Edge (регламент skills/home-lab-network)
- SNI-map `jin.mytolm.ru` уже есть → переключить upstream `:9445` (joplin) на `:9446`.
- конфиг `deploy/nginx-jin.conf` — уже на :9446; положить в конфиги nginx на .13/.200/.63 согласно регламенту.
- `nginx -s reload` на .13/.200/.63.
- certbot на .13; cert-sync на .63; обновить whitelist в cert-export.sh (если домен новый ключ — не требуется, cert тот же).
- Проверка снаружи: `curl -s https://jin.mytolm.ru/api/sync/changes` → JSON 401 (не HTML joplin).

## 3. Бэкапы Litestream (.63 → S3 big-nas 192.168.1.64)
- sidecar-контейнер litestream c `replica` на minio/s3, путь `/data/pn.sqlite3`.
- Проверка восстановления на тестовой копии (документировать команду `litestream restore`).

## 4. Миграция из joplin
- Экспорт joplin: jex (sqlite) или ENEX по всем ноутбу.
- Импорт в PersonalNotes: `pn import --fmt enex --path <файл>` (клиент с PAT write) — либо `--fmt md` из md-экспорта.
- После сверки счётчиков: остановить joplin-контейнер (.63), оставить выключенным на неделю.

## 5. PAT для устройств/агентов
- Логин клиента → создать PAT в админке/через `/api/pat` с нужными scope.
- MCP на ноутбуке: env `PN_URL=https://jin.mytolm.ru PN_PAT=*** PN_PASSWORD=*** PN_MCP_CACHE=%LOCALAPPDATA%\pnmcp\cache.db`.

## 6. Откат
- Переключить SNI-map обратно на :9445, reload nginx — joplin как был.

## Чек-лист готовности (уже сделано с этой стороны)
- [x] сервер/клиент/MCP/pwa в main, все тесты зелёные (server 52+, pncore-py 97+, mcp 44+, dart 29, flutter 12+)
- [x] Dockerfile + compose (порт 127.0.0.1:9446, env-bootstrap owner)
- [x] deploy/nginx-jin.conf готов
- [x] ENEX импорт (M3) — см. git log
- [ ] доступ к .63 (VPN) — от вас
- [ ] секреты .env — от вас (или я сгенерю и вы сохраните)
