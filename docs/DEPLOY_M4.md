# Деплой PersonalNotes на homelab (M4)
# Обновлено 2026-11-29 по факту живого деплоя (агент, ssh-ключ). Host .63 = llm-storage (docker 29.1).
# Репозиторий на хосте: /home/mikkato/PersonalNotes (read-only deploy-ключ, core.sshCommand настроен).

## Статус (проверено живыми пробами, 2026-11-29 ~01:30)
- [x] Контейнер `server-pnserver-1` живёт на .63: 127.0.0.1:9447→8000, restart=unless-stopped, RestartCount=0
- [x] .env на хосте (600): владелец tolmachev.me@gmail.com; пароль = server/.env PN_BOOTSTRAP_PASSWORD (только на .63, в git не попадает)
- [x] Миграции применены; curl: /api/sync/changes → 401 без токена, /api/auth/login → 200 с токеном
- [x] compose: healthcheck (TCP 8000), ротация логов 10m×3
- [x] volume server_pn-data → /var/lib/docker/volumes/server_pn-data/_data (диск / 28% занято, 68G свободно)
- [x] nginx-jin.conf — TLS-терминатор на .63:9446 → proxy_pass 127.0.0.1:9447 (порт compose = 9447 СПЕЦИАЛЬНО: 9446 занимает nginx)
- [x] netdata уже стоит на .63

## Осталось
### Только пользователь (нет доступа с агента)
1. **Cert**: .13 → `certbot -d jin.mytolm.ru` (per-domain схема) + whitelist cert-export.sh.
2. **Edge SNI-map** (.13/.200): записи `jin.mytolm.ru` там НЕТ (DNS jin → 170.168.100.53 = публичный edge; с SNI=jin сейчас дефолтный бэкенд). Добавить upstream 192.168.1.63:9446; уточнить proxy_protocol (listen в nginx-jin.conf без него — расскомментировать при необходимости), reload.
3. ~~S3 big-nas~~ **ГОТОВО (.64)**: MinIO systemd :9000 (loopback+ufw с .63), бакет pn-backups, ключи в /data/minio/credentials.env (600).

### Агент (после пунктов выше)
4. .63: install -d /etc/nginx/ssl/jin.mytolm.ru; cert-sync.sh в cron; ln -s deploy/nginx-jin.conf → sites-enabled; nginx -t && reload.
5. ~~Litestream~~ **ГОТОВО**: сайдкар в compose (pn-data->/db), snapshot+L1 compaction живые; restore-дрель: rc=0, integrity ok, core_user восстановлен.
6. Снаружи: `curl -s https://jin.mytolm.ru/api/sync/changes` → JSON 401.

## Исторические заметки
- Joplin с .63 удалён — миграции нет; ENEX-импорт в `pn` CLI готов для архивных .enex.
- Откат = убрать SNI-запись jin с edge.
- Инциденты деплоя (в git): U+2026 внутри имён переменных compose (битая запись агента); uv-cache под non-root; uvicorn не поддерживает --threads.
