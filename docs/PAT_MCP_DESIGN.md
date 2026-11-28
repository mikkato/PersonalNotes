# PersonalNotes — PAT + MCP-сервер (M3). Дизайн v1
Дата: 2026-11-28. Статус: проект для кодера. Все решения ниже — заморожены (по одному варианту на каждый вопрос); расхождение с кодом = правка кода, не документа. Основа: SPEC §0/решение 10, §2.6, §6 (веха M3); PROTOCOL §1, §2, §3, §4, §6, §7.

## 0. Обзор

- **PAT** — long-lived Bearer-токен `pn_<secret>`; сервер хранит только SHA-256-хеш. Аутентифицирует те же sync-endpoints, что JWT, плюс проверки scope. PAT не создаёт DeviceSession и не участвует в refresh-машинерии.
- **MCP-сервер** (`mcp/`, пакет `pnmcp`) — stdio-обёртка. Транспорт к серверу — PAT (сервер слеп: гоняет opaque base64). Дешифровка — локально через `pncore`: MK из `PN_PASSWORD` по PROTOCOL §1. Сервер никогда не видит plaintext и не ищет.
- Минимальные правки `pncore`: PAT-режим в `SyncClient` + unseal tag/folder-конвертов. Больше в pncore не лазаем.

## 1. Модель PAT (Django)

Новая модель в `server/core/models.py` (миграция `0003_pat`):

```python
def _pat_prefix_plain():  # вызывается только в Pat.create()
    ...

class Pat(models.Model):
    SCOPES = ("read", "write", "publish")
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(User, on_delete=models.CASCADE, related_name="pats")
    name = models.CharField(max_length=100)                 # "claude-desktop", "backup-cron"
    scopes = models.JSONField(default=list)                  # ["read","write"] ⊆ SCOPES
    prefix = models.CharField(max_length=16)                 # "pn_Ab3dEf9" — первые 11 символов, для списка
    token_hash = models.CharField(max_length=64, unique=True)  # sha256 hex от ВСЕГО токена
    expires_at = models.DateTimeField(null=True, blank=True)   # null = бессрочный
    last_used_at = models.DateTimeField(null=True, blank=True)
    revoked = models.BooleanField(default=False)
    created_at = models.DateTimeField(auto_now_add=True)

    @staticmethod
    def h(t: str) -> str: return hashlib.sha256(t.encode()).hexdigest()

    @classmethod
    def create_for(cls, user, name, scopes, expires_at=None) -> tuple["Pat", str]:
        secret = secrets.token_urlsafe(32)          # 43 символа [A-Za-z0-9_-]
        plain = "pn_" + secret                      # итого 46 символов
        pat = cls.objects.create(user=user, name=name, scopes=sorted(scopes),
                                 prefix=plain[:11], token_hash=cls.h(plain),
                                 expires_at=expires_at)
        return pat, plain                           # plain отдаётся РОВНО ОДИН РАЗ

    @property
    def active(self) -> bool:
        return not self.revoked and (self.expires_at is None or self.expires_at > timezone.now())
```

Решения:
- Формат: `^pn_[A-Za-z0-9_-]{43}$`. Проверять regex'ом до хеширования (дешёвый фильтр мусора).
- Хеш — SHA-256 hex (как `DeviceSession.h`), без Argon2: токен 256-битный, brute-force нереален, а Lookup-скорость важна на каждом запросе.
- `created_by`/`for_user` не разделяем: PAT всегда принадлежит тому, кто его создал (`user`).
- Отзыв — мягкий флаг `revoked` (как DeviceSession); запись остаётся для аудита.

### Админка (`server/core/admin.py`)

```python
@admin.register(Pat)
class PatAdmin(admin.ModelAdmin):
    list_display = ["name", "user", "prefix", "scopes", "expires_at", "last_used_at", "revoked"]
    list_filter = ["revoked"]
    search_fields = ["name", "prefix", "user__email"]
    readonly_fields = ["prefix", "token_hash", "created_at"]
    actions = ["revoke"]
    @admin.action(description="Revoke")
    def revoke(self, request, qs): qs.update(revoked=True)
```
Создавать PAT из админки нельзя (`has_add_permission → False`; секрета всё равно нет).

## 2. Аутентификация PAT (DRF)

### 2.1 `PATAuthentication` в `server/core/auth.py`

```python
class PATAuthentication(BaseAuthentication):
    def authenticate(self, request):
        hdr = request.headers.get("Authorization", "")
        if not hdr.startswith("Bearer pn_"):
            return None                                   # не наш — передаём дальше
        token = hdr[7:]
        if not _PAT_RE.match(token):                      # ^pn_[A-Za-z0-9_-]{43}$
            raise AuthenticationFailed("bad token")
        pat = Pat.objects.select_related("user").filter(token_hash=Pat.h(token)).first()
        if pat is None:
            raise AuthenticationFailed("bad token")
        if not pat.active:
            raise AuthenticationFailed("token revoked or expired")
        if not pat.user.is_active:
            raise AuthenticationFailed("user inactive")
        now = _now()
        if pat.last_used_at is None or now - pat.last_used_at > timedelta(seconds=60):
            Pat.objects.filter(pk=pat.pk).update(last_used_at=now)   # throttle write amplification
        return (pat.user, pat)                            # request.auth — Pat, НЕ DeviceSession
```

- Порядок в `REST_FRAMEWORK["DEFAULT_AUTHENTICATION_CLASSES"]`: `["core.auth.PATAuthentication", "core.auth.JWTAuthentication"]`. `JWTAuthentication` падает на невалидном JWT; PAT-токен к нему не доходит (префикс отсекается в PATAuthentication).
- `request.auth` для PAT-запросов — экземпляр `Pat`. Отсюда железное правило (§2.3): эндпоинты с device-семантикой обязаны проверять тип `request.auth`.

### 2.2 Enforcement scope — таблица (заморожено)

Helper в `server/core/views.py`:

```python
def require_scope(request, scope: str):
    """Вернуть None (пусто) или JsonResponse 403. JWT-сессии проходят всегда."""
    from .models import Pat
    if not isinstance(request.auth, Pat):
        return None
    if scope not in (request.auth.scopes or []):
        return _err("insufficient scope", 403)
    return None
```

Каждый вызывается первой строкой view после проверки метода.

| Endpoint | JWT | PAT: нужен scope |
|---|---|---|
| `GET /api/items` | ✅ | `read` |
| `POST /api/items` | ✅ | `write` |
| `PUT /api/items/<id>` | ✅ | `write` |
| `GET /api/items/<id>/revisions[/<v>]` | ✅ | `read` |
| `POST /api/items/<id>/revert` | ✅ | `write` |
| `POST /api/items/<id>/publish` | ✅ | `publish` |
| `DELETE /api/items/<id>/publish` | ✅ | `publish` |
| `GET /api/sync/changes` | ✅ | `read` |
| `GET /api/events` (SSE) | ✅ только JWT | PAT-запрос на SSE → 403 `"pat not allowed"` |
| `POST /api/auth/refresh`, `/logout` | ✅ только JWT | PAT → 403 (см. §2.3) |
| `GET /api/devices`, `POST /api/devices/<id>/revoke` | ✅ только JWT | PAT → 403 |
| `/api/pat/*` (§3) | ✅ только JWT | PAT → 401 (PAT не может управлять PAT'ами) |
| `GET /p/<slug>/`, `register`, `login` | без auth | без изменений |

Ошибки: 401 `{"error":"bad token"|"token revoked or expired"}`, 403 `{"error":"insufficient scope"|"pat not allowed"}` — формат единого `{error}` сохранён.

### 2.3 JWT-only эндпоинты

`logout`, `refresh` (без auth-класса вообще — ок как есть), `devices`, `revoke_device`, `events`: явно `@authentication_classes([JWTAuthentication])` и в `logout`/`devices` ничего не менять (они и так предполагают `request.auth = DeviceSession`). Для `events` (query-параметр `?access=`) ничего не добавляем: PAT-запрос без валидного JWT-заголовка/параметра получает стандартный 401/403. `GET /api/items` и т.д. оставаем на дефолтном списке из двух классов.

### 2.4 Изоляция

Никаких новых правил: все view уже фильтруют `request.user.items` / `Change.objects.filter(user=request.user)`. PAT аутентифицирует как владельца токена → пользовательская изоляция наследуется бесплатно. Device-семантика (sid, refresh family) к PAT не применяется — см. §2.3.

Ратейлимит: в этом инкременте НЕ делаем (пометка на M4, вместе с `django-ratelimit` на login).

## 3. `/api/pat/*` — CRUD для владельца токенов

Только JWT-сессия (`@authentication_classes([JWTAuthentication])`). Scope'ы PAT здесь не применяются (PAT на `/api/pat/*` — 401, §2.2).

| Метод/путь | Тело | Ответ |
|---|---|---|
| `GET /api/pat` | — | `200 {"pats":[{"id","name","scopes","prefix","createdAt","expiresAt","lastUsedAt","revoked"}]}` (свои, новые сначала; без revoked-фильтра — видно всё) |
| `POST /api/pat` | `{"name":str≤100,"scopes":["read","write","publish"], "expiresInDays":int? (1..3650, null=вечно)}` | `201 {"pat":{...как в списке},"token":"pn_..."}` — `token` только здесь |
| `POST /api/pat/<id>/revoke` | — | `200 {"ok":true}`; чужой/несуществующий id → `404` |

- Валидация: `scopes` — непустой список ⊆ {read,write,publish}, дедупликация; иначе 400 через `_validate` (новый `PatIn` serializer в `serializers.py`).
- Отзыв — только мягкий (POST revoke). PUT/PATCH нет: редактирования токена не существует, только пересоздать.
- URL'ы в `pnserver/urls.py`: три `path(...)`.

## 4. Архитектура MCP-сервера

```
агент (Claude Desktop и т.п.)
   │ stdio (JSON-RPC MCP)
pnmcp.server (FastMCP, transport="stdio")
   │ чистые функции pnmcp/tools.py ← единая точка тестуемости
   │ pncore.SyncClient(pat=..., password=PN_PASSWORD→MK)   httpx
   ▼
PersonalNotes server (PAT auth, слепой sync)
локально: SQLite-кэш pnmcp (plaintext только здесь)
```

### 4.1 Аутентификация и MK (заморожено: без login-эндпоинта)

PAT используется как Bearer-токен напрямую, обмен «PAT → JWT» НЕ вводим (лишний эндпоинт, лишняя револкация, сервер всё равно слеп). Минимальная правка `pncore/sync.py`:

```python
@dataclass
class SyncClient:
    ...
    pat: str | None = None          # новый field
    def _headers(self):
        tok = self.access_token or self.pat
        return {"Authorization": f"Bearer {tok}"} if tok else {}
    def login(self):
        if self.pat:                 # PAT: сессий нет, логин не нужен
            return
        if not self.password:
            raise RuntimeError("login requires password or pat")
        ...как сейчас...
```
Дальше весь существующий `push()/pull()/sync()` работает поверх PAT без изменений (409-merge путь тоже).

MK: `SyncClient(email=PN_EMAIL, password=PN_PASSWORD, pat=PN_PAT)` — `__post_init__` уже считает `mk_from_password(email, password)` (PROTOCOL §1), сервер про пароль не узнаёт ничего. Требование: `PN_EMAIL` + `PN_PASSWORD` + `PN_PAT` обязательны; email обязан совпадать с владельцем PAT (иначе unseal даст `SealError` — это достаточная проверка).

### 4.2 Конфиг `mcp/pnmcp/config.py` (расширить)

| Env | Значение по умолчанию |
|---|---|
| `PN_URL` | `https://jin.mytolm.ru` (уже есть) |
| `PN_EMAIL` | — (обязателен) |
| `PN_PASSWORD` | — (обязателен, только для MK) |
| `PN_PAT` | — (обязателен, `pn_...`) |
| `PN_MCP_CACHE` | `%LOCALAPPDATA%/pnmcp/cache.db` (Windows), fallback `~/.local/share/pnmcp/cache.db` (POSIX) |
| `PN_MCP_TTL` | `5.0` (секунд; TTL инкрементального pull) |
| `PN_TOKEN_FILE` | остаётся (для pn CLI), MCP его не трогает |

`Config.from_env()` читает всё; `PN_PAT` валидируется regex.

### 4.3 Транспорт и точка входа

`mcp/pnmcp/server.py`:

```python
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("personalnotes")
# 9 @mcp.tool() обёрток → вызывают чистые функции из pnmcp/tools.py
def main() -> None:   # entry point pnmcp.server:main (уже объявлен в pyproject)
    cfg = Config.from_env()          # при отсутствии env — sys.exit(2) с внятным сообщением
    session = Session(cfg)           # pnmcp/client.py: SyncClient + LocalCache, lazy init
    mcp.run(transport="stdio")       # синхронные tool-функции
```
Слой `Session` (`pnmcp/client.py`): владеет `SyncClient` (с `pat`) + `LocalCache`; метод `sync_if_stale()` — инкрементальный pull по TTL; методы инструментов — тонкий dispatch в `pnmcp/tools.py`.

## 5. Контракты MCP-инструментов

Все возвращают JSON-совместимые dict/list (FastMCP сериализует). Ошибки — бросок `ToolError(text)` (SDK mcp) с человекочитаемым текстом: `"not found"`, `"insufficient scope: write"`, `"bad id"`. Поля ответа — camelCase (как wire).

Общее: каждый инструмент перед работой вызывает `session.sync_if_stale()`. Все id — ULID-строки; не-ULID вход → ошибка до network.

### 5.1 Read-инструменты (scope `read`)

**`list_notes(limit: int = 50, offset: int = 0, folderId: str|null = null, tag: str|null = null, includeTrashed: bool = false, sort: "updated"|"created"|"title" = "updated")`**
→ `[{"id","title","tags":[...],"folderId","pinned","markdown","deleted","updatedAt","version"}]`
Берётся из кэша (`kind="note"`, plaintext-колонки). `title` — meta-кэш, при пустом — первая строка text. Сортировка локальная. `deleted`-заметки исключены, если `includeTrashed`.

**`search_notes(query: str, limit: int = 20)`**
→ `[{"id","title","score","snippet"}]`
Поиск **только клиентский** (SPEC 2.3): SQLite FTS5 по plaintext `title, text` из кэша (см. §6): `SELECT ... MATCH bm25(...)`, `snippet()` по колонке text, `LIMIT`. Русский/эмодзи — tokenizer `unicode61` (FTS5 стандарт, suffices; stemming не включаем). Сервер не вызывается вообще (кроме sync_if_stale).

**`get_note(id: str)`**
→ `{"id","text","title","tags","pinned","folderId","markdown","deleted","trashedAt","version","updatedAt","published"}`
Из кэша: envelope дешифруется локально (`pncore.unseal_note(id, mk, envelope)`), plaintext в кэше уже есть после pull — повторного unseal нет (см. §6).

**`list_tags()`** → `[{"id","name","index","noteCount"}]`
**`list_folders()`** → `[{"id","name","index","noteCount"}]`
Items `kind="tag"/"folder"`: имя — из тела-конверта `{"name","index}`. Нужна минимальная правка pncore (`crypto.py`):

```python
def unseal_tagfolder(item_id: str, mk: bytes, envelope_b64: str) -> dict:
    """Тот же §2-конверт, тело {"name":...,"index":int} → dict."""
```
(реализация = `unseal_note`, только без требования ключа `text`; `seal_tagfolder` не нужен — MCP не создаёт теги/папки в этом инкременте). `noteCount` — count заметок в кэше с этим folderId / тегом.

### 5.2 Write-инструменты (scope `write`; гейт — §5.4)

**`create_note(text: str, tags: [str] = [], folderId: str|null = null, pinned: bool = false, markdown: bool = true)`**
→ `{"id","title","version"}`
Шаги: `id = ulid()`; sealedMeta = `{"title": первая_строка(text), tags, pinned, folderId, markdown, deleted:false, trashedAt:null}`; `client.new_note(id, text, meta, open_meta={"deleted":False,"sortKey":"0|"+ulid(),"folderOpenId":folderId,"published":False})` (pncore `seal_note`); `client.push()` (POST /api/items, идемпотентен по id); `cache.upsert(item)` из ack-ответа.

**`update_note(id: str, text: str|null = null, append: str|null = null, tags: [str]|null = null, pinned: bool|null = null, folderId: str|null = null, clearFolder: bool = false)`**
→ `{"id","version"}`
Требования: ровно одно из `text`/`append` ИЛИ хотя бы одно из meta-полей, иначе ошибка. Семантика: unseal текущей (из кэша) → применить изменения (`append` = `text + "\n" + append`; `folderId` — заменить, `clearFolder` — null) → `title` пересчитать при изменении text → `client.set_note(...)` → `client.push()` → обновить кэш. 409 merge обрабатывает `SyncClient.push` (PROTOCOL §6) — маркеры конфликта останутся в тексте, это канон.
`openMeta.deleted` при update не трогаем (restore/trash — отдельные инструменты).

**`trash_note(id: str)`** / **`restore_note(id: str)`** → `{"id","version","deleted":bool}`
= update c meta-изменением по PROTOCOL §2/§3: `sealedMeta.deleted=true, trashedAt=nowIso` + `openMeta.deleted=true` (trash); restore — `deleted=false, trashedAt=null` в обоих. Реального удаления на сервере нет (мягкое, SPEC 2.1).

### 5.3 Publish-scope

MCP-инструмента publish в этом инкременте НЕТ (см. §8). Scope `publish` на сервере уже работает для прямых вызовов API (таблица §2.2) — агенты с `publish` смогут позже.

### 5.4 Гейт write-режима

Состав scope'ов инструментов:

| Инструмент | Требуемые scope |
|---|---|
| list_notes, search_notes, get_note, list_tags, list_folders | `read` |
| create_note | `write` |
| update_note, trash_note, restore_note | `read` + `write` (нужен pull/unseal перед записью) |

Проверка делается в `Session` ДО любого HTTP: `if "write" not in cfg.scopes → ToolError("insufficient scope: write")`. Откуда pnmcp знает scope'ы: замороженное решение — **scope'ы объявляет пользователь в env** `PN_MCP_SCOPES="read,write"` (по умолчанию `read`); GET /api/pat для этого не используется (эндпоинт JWT-only). Это декларация намерений клиента (защита от случайной записи), а не механизм безопасности; безопасность обеспечивает сервер (403). Неправильная декларация → сервер ответит 403, текст ошибки ToolError пробрасывается как есть.

## 6. Локальный кэш MCP (SQLite)

Файл: `PN_MCP_CACHE` или `%LOCALAPPDATA%/pnmcp/cache.db` (создаётся с `mkdir -p`, chmod 600 на POSIX). Plaintext живёт только здесь (SPEC 2.3).

```sql
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);          -- 'cursor', 'lastSyncAt'
CREATE TABLE items(id TEXT PRIMARY KEY, kind TEXT NOT NULL,
  envelope TEXT NOT NULL,           -- base64 envelope (только для ре-шифровки не нужен, нужен для ghost)
  open_meta TEXT NOT NULL,          -- json
  version INTEGER NOT NULL, updated_at TEXT NOT NULL,
  title TEXT, text TEXT,            -- plaintext из sealed*, NULL для tag/folder
  tags TEXT,                        -- json-массив
  folder_id TEXT, deleted INTEGER NOT NULL DEFAULT 0);
CREATE VIRTUAL TABLE items_fts USING fts5(id UNINDEXED, title, text);
CREATE INDEX items_folder ON items(folder_id);
```

Схема сознательно ближе к PROTOCOL §6, чем один-в-один: ghost/synced_version/dirty живут в памяти `SyncClient` (MCP — единственный писатель своего процесса, outbox между запусками не нужен: перед каждой write-операцией `Session` делает полный `sync()`, dirty-состояния из прошлого запуска не накапливаем — при старте, если в памяти пусто, всё равно был бы pull).

Правила:
- **Первый запуск**: `cursor=0`, pull выкачивает всё (`GET /api/sync/changes` пачками по 200), каждый item → unseal → plaintext-колонки + FTS-строка (для `kind="note"`; tag/folder → `name` в `title`, text NULL).
- **Дальше**: `pull()` от сохранённого cursor; применённые items → re-unseal → REPLACE в `items`/`items_fts`.
- **TTL**: инструмент вызывает `sync_if_stale()`: если `now - lastSyncAt > PN_MCP_TTL` (5 c) — `client.sync()` (push локальных dirty, если остались, затем pull). write-инструменты делают полный `sync()` безусловно.
- Запись в кэш только из ack-ответов / pull — никогда «оптимистично».

Модуль `pnmcp/cache.py`: `LocalCache(path)`: `upsert(item_payload, mk)`, `replace_fts_row(id, title, text)`, `get_note(id)`, `list_notes(...)`, `search(query, limit)`, `list_kind(kind)`, `cursor`/`set_cursor`, `last_sync`/`touch_sync`. `client.pull()` расширить hook'ом нельзя (pncore не трогаем) → `Session` после `client.sync()` сам прогоняет изменённые id из `client.items` через diff с кэшем (сравнение по version) — просто и достаточно при ≤200k заметок; полный re-check дешёв (SQLite WAL).

## 7. Матрица тестов

### 7.1 `server/tests/test_pat.py` (django+pytest, как test_api.py)

| # | Тест | Ожидание |
|---|---|---|
| 1 | create PAT через `POST /api/pat` (JWT) | 201, `token` матчит `^pn_[A-Za-z0-9_-]{43}$`, в БД только hash (plain не встречается) |
| 2 | `GET /api/pat` | список свои, без чужих; `prefix` виден |
| 3 | bad scopes (`["admin"]`, `[]`) | 400 |
| 4 | PAT `read`: GET /api/items, GET /api/sync/changes | 200 |
| 5 | PAT `read`: POST /api/items | 403 insufficient scope |
| 6 | PAT `write`: POST/PUT item | 201/200 |
| 7 | PAT `read`: PUT | 403 |
| 8 | PAT `write` без publish: POST /api/items/<id>/publish | 403 |
| 9 | PAT `publish`: publish+unpublish | 200 |
| 10 | revoke: `POST /api/pat/<id>/revoke` → GET /api/items | 200 → 401 |
| 11 | expiry: `expires_at` в прошлом | 401 |
| 12 | bad/garbage token, JWT-токен в PAT-слоте и наоборот | 401 |
| 13 | изоляция: PAT юзера A → GET item юзера B | 404 |
| 14 | PAT на `POST /api/auth/refresh` (body с refresh-токеном PAT-юзера) — refresh идёт без auth-класса; PAT на `POST /api/auth/logout`, `GET /api/devices` | 403 pat not allowed |
| 15 | PAT на `/api/pat/*` | 401 |
| 16 | `last_used_at` проставлен после первого запроса | ≠ null |

Команда: `cd server; uv run pytest tests/test_pat.py` (затем весь `uv run pytest` — не должно ничего сломаться: текущие 20 тестов используют JWT, дефолтный список из двух auth-классов их не трогает).

### 7.2 `pn-core/py/pncore/tests` — дополнения

- `test_sync.py`: `SyncClient(pat=...)` — заголовок `Bearer pn_...` уходит, `login()` no-op; в `FakeServer` добавить ветку проверки PAT-заголовка.
- `test_crypto.py`: вектор round-trip `seal_note`-конверта с телом `{"name","index}` → `unseal_tagfolder`; tamper → `SealError`.

Команда: `cd pn-core/py; uv run pytest`.

### 7.3 `mcp/tests/` (решение: fake-транспорт, не живой Django)

Живой Django из mcp-тестов НЕ поднимаем (кроссплатформенность, скорость, conftest-связка двух venv). Канон: `httpx.MockTransport` поверх `pncore.tests`-подобного `FakeServer` (тот же паттерн, что `pn-core/py/pncore/tests/test_sync.py`), кэш — `tmp_path/cache.db`. Тестируем слой `pnmcp/tools.py` напрямую (без stdio-рукопожатия MCP).

| Файл | Тесты |
|---|---|
| `mcp/tests/test_tools_read.py` | first-pull → list_notes/get_note (рус. текст, эмодзи); list_tags/list_folders (unseal tagfolder); search_notes находит по телу incl. русский, snippet непустой; filter by tag/folderId; includeTrashed |
| `mcp/tests/test_tools_write.py` | create_note → POST body ушёл зашифрованным (в FakeServer body ≠ содержит plaintext!), get_note читает обратно; update_note text/append/tags; trash/restore → deleted в sealedMeta+openMeta; 409-merge путь (FakeServer отдаёт конфликт) без потери обеих правок; гейт: scopes=["read"] → create_note даёт ToolError ДО любого HTTP (счётчик запросов FakeServer = 0) |
| `mcp/tests/test_cache.py` | инкрементальный pull по cursor (FTS обновлён, удалённый remote item удалён из кэша за счёт op=delete); TTL: второй вызов без истечения не дёргает сеть; кэш переживает перезапуск LocalCache |
| `mcp/tests/test_config.py` | from_env: обязательные переменные, regex PAT, default-путь кэша |

Мок для scope-гейта: `Session(scopes=...)` конструируется в тесте явно.
Команда: `cd mcp; uv run pytest`.

### 7.4 Финальная проверка инкремента

```
cd server    && uv run pytest          # 20 + ~16 новых
cd ../pn-core/py && uv run pytest      # 73 + ~4 новых
cd ../mcp    && uv run pytest          # новые
```
Ручная smoke (после деплоя): сгенерить PAT в PWA-нет — через `POST /api/pat` curl'ом; `PN_PAT=... PN_PASSWORD=... pnmcp` + MCP inspector, либо `pn` CLI не годится — просто curl с PAT: `curl -H "Authorization: Bearer pn_..." $PN_URL/api/sync/changes`.

## 8. Нецели этого инкремента

- SSE/`/api/events` в MCP (агент перечитывает по TTL-пуллу; push-триггера нет).
- Инструменты publish/unpublish и конвертация `pn://` ссылок в publish-снимке.
- PWA/Flutter: никаких изменений UI (экран PAT'ов в PWA — позже; пока управление через curl/админку).
- Создание/переименование тегов и папок из MCP; revert/ревизии из MCP.
- Ратейлимиты PAT; ротация/продление токенов; создание PAT админом от имени юзера.
- SQLite-ghost/outbox между запусками MCP (§6).
- pncore-dart/pncore-ts не трогаем.

## 9. Чеклист по файлам (порядок = порядок выполнения)

1. `server/core/models.py` — модель `Pat` (§1). → `python manage.py makemigrations core` (файл `0003_pat.py`).
2. `server/core/auth.py` — `PATAuthentication` + `_PAT_RE` (§2.1).
3. `server/pnserver/settings.py` — `DEFAULT_AUTHENTICATION_CLASSES = [PAT, JWT]` (§2.1).
4. `server/core/views.py` — `require_scope()` (§2.2); вставить проверки в `items_collection` (GET→read/POST→write), `item_detail` (write), `revisions_list`/`revision_detail` (read), `item_revert` (write), `item_publish` (publish), `changes` (read); `logout`/`devices`/`revoke_device` — `@authentication_classes([JWTAuthentication])` + 403 `"pat not allowed"` при `isinstance(request.auth, Pat)`.
5. `server/core/serializers.py` — `PatIn` (name, scopes, expiresInDays nullable).
6. `server/core/views.py` — `pat_list`, `pat_create`, `pat_revoke` (§3, JWT-only).
7. `server/pnserver/urls.py` — 3 URL для `/api/pat` (§3).
8. `server/core/admin.py` — `PatAdmin` (§1).
9. `server/tests/test_pat.py` — таблица §7.1. Прогон: `cd server; uv run pytest`.
10. `pn-core/py/pncore/sync.py` — поле `pat`, `_headers`, guard в `login()` (§4.1); `pn-core/py/pncore/crypto.py` — `unseal_tagfolder` (§5.1); тесты §7.2. Прогон: `cd pn-core/py; uv run pytest`.
11. `mcp/pnmcp/config.py` — `PN_PAT`, `PN_MCP_CACHE`, `PN_MCP_TTL`, `PN_MCP_SCOPES` + валидация (§4.2).
12. `mcp/pnmcp/cache.py` — `LocalCache` (схема и API §6).
13. `mcp/pnmcp/client.py` — `Session`: SyncClient(pat+MK) + cache, `sync_if_stale()`, scope-гейт (§5.4).
14. `mcp/pnmcp/tools.py` — 9 чистых инструментов (§5.1–5.2).
15. `mcp/pnmcp/server.py` — FastMCP-обёртки + `main()` stdio (§4.3).
16. `mcp/tests/{conftest,test_tools_read,test_tools_write,test_cache,test_config}.py` — §7.3 (conftest: `FakeServer` с PAT-проверкой, fixture tmp-кэша). Прогон: `cd mcp; uv run pytest`.
17. Финальный прогон всех трёх наборов (§7.4). Коммит НЕ делает кодер этого инкремента без отмашки владельца.
