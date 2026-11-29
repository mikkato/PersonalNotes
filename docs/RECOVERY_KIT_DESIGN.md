# Recovery Kit — дизайн (заморожено 2026-11-29)

Контракт. Все реализации (pncore-py, pncore-dart, pwa/TS, server, client) обязаны
следовать буквально; расхождение = баг. Основа: SPEC.md §2.3 («master key в
age-файле + 12 recovery-кодов»), PROTOCOL.md §1/§2/§7, `pncore/crypto.py`
(авторитетная крипто-ссылка).

Заменяет PROTOCOL.md §1 «Recovery kit» (`.pnrecovery.json` с открытым
`masterKeyHex`) — этот формат объявлен **legacy**: читается только утилитой
`pn kit-migrate` (см. §D3), никогда не генерируется, не показывается в UI.

Обозначения: `||` — конкатенация байтов; все целые в заголовках — big-endian;
base64 — канонический RFC 4648 с паддингом (как §2 PROTOCOL).

---

## Часть A. Решения (по одному на пункт, без «или»)

### D1. Содержимое и формат kit-файла

**Конструкция вместо age.** Библиотеки age нет ни в Python, ни в Dart стека
(PROTOCOL §7 фиксирует примитивы: XChaCha20-Poly1305 + Argon2id + HKDF).
«age-файл» из SPEC реализуется эквивалентной конструкцией в стиле `pncore/crypto.py`:

- `KitKey` — 32 случайных байта (CSPRNG ОС). Это «секрет комплекта».
- Файл `.pnkit` шифруется XChaCha20-Poly1305 ключом
  `FK = HKDF-SHA256(ikm = Argon2id(KitKey_bytes, salt=SHA256("pn/v1|kit|" + lowercase(email)), m=65536, t=3, p=1, 32B), salt=b"pn/kit", info=b"", 32B)`.
  Аргументом Argon2 идут **сырые байты KitKey** (не hex, не words). Соляной
  детерминизм повторяет §1 (`KDF_SALT = SHA256("pn/v1|"+email)`), доменная
  метка `pn/kit|` исключает коллизию солью MK. HKDF-соль `pn/kit` симметрична
  `pn/mk`.
- Plaintext payload (внутри шифротекста): компактный JSON
  `{"v":1,"email":"...","masterKeyHex":"<64 hex>","createdAt":"<ISO8601 UTC ms>"}`
  (separators `(",",":")`, ensure_ascii=False, sort_keys=True — как `seal_note`).
- AAD = `b"PNRK1" || lowercase(email)_utf8`. Файл привязан к email: файл от
  чужого аккаунта не откроется «невольно» и подделка поля email внутри
  payload невозможна молча.
- Формат **не** использует age X25519/scryptrecipient: расшифровка возможна
  только из KitKey (через файл-пароль или Shamir-коды), идентификаторов
  получателей нет — это осознанный отказ от внешней зависимости, а не упрощение
  безопасности: криптосвойства те же (KDF-устойчивый пароль + AEAD).

### D2. 12 recovery-кодов: Shamir над GF(2^8), k=4 из n=12

- Схема: **Shamir Secret Sharing над GF(2^8)** (полином `x^8+x^4+x^3+x+1`,
 _mul_ — стандартный AES-field), секрет = 32 байта KitKey, побайтно.
- Параметры: `n = 12`, `k = 4` (фиксируем жёстко; восстановление — ровно по
  ≥4 различным кодам; «12 кодов» из SPEC выполняются, к=4 — компромисс
  отказоустойчивости (переживаем потерю 8) и collusion-стоимости). Полином
  степени 3, случайный, коэффициенты из CSPRNG, `P(0) = secret_byte`, точка
  `x = index ∈ 1..12` (x=0 — только секрет, share берутся при x=1..12).
- Индекс кода x зашит внутрь кода (см. packing §C3); дубликаты x — ошибка
  реконструкции.
- Кодировка кода и алфавит — §C3. Alphabet: **Crockford base32 без I/L/O/U**
  (верхний регистр; при вводе допускаются пробелы, дефисы и нижний регистр —
  нормализуются). Проверка — Fletcher-8 (не CRC:
  ловит перестановки соседних символов). Контрольная сумма НЕ даёт секрет —
  только typo-detector; подлинность комплекта обеспечивает AEAD-тег файла.
- Слово-пароль kit (путь «файл + слова»): 32 слова = 32 байта KitKey, каждый
  байт → слово из встроенного списка `wordlist256` (первые 256 по алфавиту
  слов BIP-39 English, индекс 0..255). Один байт — одно слово. Слово-пароль
  нигде отдельно не хранится — он полностью выводим из KitKey (эквивалентен
  самому KitKey
  и не является «вторым фактором» — см. угрозы §E).
- Реконструкция: Lagrange-интерполяция в GF(2^8) для каждой из 32 координат по
  4+ точкам; проверка — открытие kit-файла (AEAD-тег). Ошибка тега → «коды от
  другого комплекта/битые», без различения причин (oracle не даём).

### D3. Генерация: только на клиенте при регистрации; сервер хранит минимум

- Генерирует клиент сразу после успешного `POST /api/auth/register`, до первого
  выхода на экран заметок. Сервер **не участвует** в генерации и не видит ни
  KitKey, ни MK, ни коды.
- Сервер хранит ровно три поля (решение «да, минимальный UX-хук»):
  `User.kit_fp` — 16 байт `HMAC-SHA256(key=MK, msg="pn/v1|kit|kcheck|" + lowercase(email))[:16]`,
  `User.kit_created_at`, `User.kit_updated_at`. Это fingerprint владения MK
  (для §D4 и бейджа «kit создан»), не секрет.
- Клиент шлёт `kitFp` (hex, 32) одним аддитивным полем в теле register
  (сервер: необязательное поле `kitFp`, как существующее `verifier`). Если
  клиент не поддерживает kit (старый), `kit_fp = NULL` — UI показывает
  «комплект не создан» (см. D6), регистрация не ломается.
- CLI: `pn register` (новая команда pncore/cli.py) делает register + генерацию
  комплекта + вывод 12 кодов + запись `.pnkit` атомарно. Flutter: экран
  «Recovery Kit» после первого успешного unlock, если `GET /api/auth/kit-status`
  вернул `created:false` (см. D4) — детерминированный триггер «комплект ещё не
  создан», а не эвристика.
- Legacy `.pnrecovery.json` (plaintext MK, старый PROTOCOL §1): `pn kit-migrate
  <legacy.json>` → логин обычным паролем (он у пользователя есть), читает MK из
  legacy-файла, генерит новый комплект, пишет `.pnkit`+коды, делает
  `PUT /api/auth/kit {kitFp}`. После миграции пользователь обязан удалить
  старый файл (в CLI — явный warning).

### D4. Restore: восстановление MK + zero-knowledge сброс пароля

Владение подтверждается **MK-possession по fingerprint** (не SRP-челленджем:
серверный verifier — Argon2id-хэш пароля, челлендж по нему доказывал бы знание
пароля, которого у пользователя нет — это ровно тот случай, ради которого kit).

Поток (клиент с `.pnkit` + (слова | ≥4 кода)):
1. Локально: коды → Lagrange → KitKey; либо слова → KitKey. Argon2id+HKDF (D1)
   → FK; открыть файл → MK. Неверный FK → ошибка AEAD, стоп.
2. `POST /api/auth/recovery-reset` **без auth**:
   ```json
   {"email":"a@b.c","keycheck":"<hex32: первые 16B HMAC-SHA256(MK, 'pn/v1|kit|kcheck|'+email)>",
    "password":"<новый>","kdfParams":{...},"verifier":"<hex Argon2id(newpw, SHA256('pn/v1|'+email))>"}
   ```
   `keycheck` (16B) — тот же `kit_fp`, что хранили при регистрации.
3. Сервер: `constant_time_equals(keycheck, user.kit_fp)`; не совпало/нет kit_fp
   → `403 {"error":"recovery failed"}` (без деталей). Совпало → атомарно:
   `set_password(new)`, `verifier=bytes.fromhex(verifier)`, `kdf_params=kdfParams`,
   отзыв **всех** DeviceSession (убить refresh-семейства), аудит-лог
   `recovery_reset`. Сессии kit-restore не выдаёт — пользователь входит новым
   паролем; MK при этом НЕ меняется, и клиент после входа просто кладёт
   восстановленный MK в MkSession (пересчёт из нового пароля не требуется и не
   выполняется).
4. Ретейл: `_rl_hit("recovery:{ip}", 5, 3600)` — как register. 16-байтный
   keycheck перебором не подбирается (2^-128 на попытку; лимит 5/час/IP гасит
   online-перебор по email-списку).

Инварианты: MK при смене пароля НЕ меняется (заметки не перешифруются). При
смене пароля «по-старому» (внутри сессии) kit сохраняет силу ровно поэтому.
`kit_fp` при reset не меняется.

### D5. Interop-векторы

Канонический fixture `pn-core/dart/test/fixtures/kit_vectors.json` по образцу
`seal_py.json`: генерирует pncore-py (`pncore/vectors_gen`-функция в kit.py),
dart/flutter/vitest-py-парity тесты читают и проверяют:
```json
{"v":1,"vectors":[{"id":"kit-01","email":"a@example.com","kitKeyHex":"...",
  "words":["...","..."], "argonSaltHex":"...", "fkHex":"...",
  "nonceHex":"...", "aadEmail":"a@example.com","payloadJson":"...",
  "sealedHex":"...", "codes":["...", "..."], "shareXYHex":[["01","..."],...],
  "recoveredFromCodes4Hex":"...", "mkHex":"...","keycheckHex":"..."}]}
```
Фиксированные nonce/соль в векторе (в проде — CSPRNG). Проверяются: Argon2-соль
и FK, seal→sealedHex при заданном nonce, каждый из 12 кодов декодится в
(индекс, байт share), любые 4 кода → KitKey, MK/keycheck. dart↔py обязаны
получать побайтово равные результаты. Файл один, лежит в dart/fixtures; py
тесты читают тот же путь (как принято для seal_*).

### D6. UX в Flutter-клиенте

- **Экран `KitScreen`** (после первого unlock, если kit-status.created=false):
  1. `Сгенерировать комплект` → показывает 12 кодов списком (по одному тап =
     копирование) + кнопка `Сохранить .pnkit` → `share_plus` share sheet
     (файл во временный dir, имя `pn-recovery-<ULID8>.pnkit`; никогда в
     публичный общий каталог по умолчанию) + чекбокс-гейт «я сохранил файл и
     ≥4 кода в двух местах» (пока не отмечен — выход с экрана блокируется
     soft-warning диалогом «можете потерять доступ навсегда»).
  2. После подтверждения экран больше не показывается: клиент помнит флаг
     локально, серверный источник истины — `GET /api/auth/kit-status`.
- **Экран `RecoverScreen`**: ссылка «Забыли пароль?» на LoginScreen →
  file picker `.pnkit` → radio «слова | коды» → ввод (words: поле из 32 слов
  с автодополнением по wordlist; codes: 4..12 полей, нормализация регистра/
  дефисов, дедуп по index) → поле нового пароля (тот же RegisterIn-валидатор)
  → recovery-reset → на успех: разблокировка (MK в MkSession), экран
  «доступ восстановлен, старые сессии отозваны».
- **Настройки → Recovery Kit**: статус `комплект создан <дата>`; кнопки
  «экспортировать .pnkit» (разблокировка обязательна) и «пересоздать
  комплект» (ротация, см. ниже). Повторного показа старых кодов НЕТ: коды
  нигде не хранятся, поэтому «показать коды» физически невозможно — это и
  есть смысл ротации.
- **Пересоздание комплекта** (ротация): новый KitKey, новый sealed-файл, MK в
  payload тот же; `PUT /api/auth/kit {kitFp}` (auth) обновляет
  `kit_fp/kit_updated_at`; `kitFp` сервер не интерпретирует.
- Состояния-предупреждения (точные тексты — responsibility UI, в v1 рус.):
  «Комплект не создан. Без него забытый пароль = безвозвратная потеря заметок»
  (баннер, пока created=false); «Это последний момент, когда коды можно
  увидеть» (после генерации коды больше нигде не отображаются — их можно только
  пересоздать); ошибки восстановления — одна формулировка «не удалось
  восстановить: проверьте файл и коды» (без различения «не тот файл» /
  «битые коды» — не oracle).
- pwa: в v1 scope — только парити декодирования кода (checksum/alphabet) в
  vitest; полный wizard в PWA — отдельный milestone, НЕ часть этого контракта
  (wire/формат здесь фиксируется так, чтобы PWA-реализация была возможна без
  изменений формата).

---

## Часть B. Байт-формат `.pnkit`

| Смещение | Длина | Поле | Значение / правило |
|---|---|---|---|
| 0 | 5 | magic | ASCII `PNRK1` |
| 5 | 1 | version | `0x01` |
| 6 | 32 | salt | Argon2-соль файла: `SHA256("pn/v1\|kit\|" + lowercase(email))` (детерминирована из email, D1; поле хранится для самоописания) |
| 38 | 4 | m_kib | uint32 BE = `65536` |
| 42 | 1 | t | `3` |
| 43 | 1 | p | `1` |
| 44 | 24 | nonce | XChaCha20 nonce (CSPRNG, свежий на каждую генерацию/ротацию) |
| 68 | N+16 | sealed | XChaCha20-Poly1305(key=FK, nonce, plaintext=payload JSON, AAD=`PNRK1||email`); ct‖tag |

Правила парсинга: длина ≥ 68+24+16; `magic/version/m/t/p` сверяются строго;
лишние байты после sealed — ошибка (`KitError("trailing bytes")`). Ошибки
декода — единый `KitError`, без утечки различий (AEAD-fail = «не открылся»).
Payload JSON обязателен к наличию `v==1`, `masterKeyHex` 64 hex; `email` в
payload должен равняться email из AAD (проверяет клиент).

## Часть C. Recovery-код

### C1. Shamir-слой
Секрет `KitKey[0..31]`. Для каждого байта `s_j`: полином `P_j(x)=s_j ⊕ c1·x ⊕ … ⊕ c3·x³`
над GF(2^8) (poly `0x11B`), `x=i` для кода i (1..12). Share-вектор кода `i`:
`share[i] = (P_1(i), …, P_32(i))` (32 байта).

### C2. Реконструкция (процедура)
С нормализованных кодов берутся `(x, share_bytes)`; дубликаты x — ошибка;
`|x| ≥ 4`. Для каждой позиции 0..31: Лагранж в GF(2^8), `λ = Π (x_m·(x_i⊕x_m)^-1)`,
`secret_j = Σ λ_i · share_i[j]`. Результат — KitKey. Дальше — обычный путь D1
(Argon2id→HKDF→FK→открытие файла). Без софта: CLI `pn kit-open` (D3);
бумажная реконструкция 128-битного секрета вручную не предлагается.

### C3. Кодировка кода (56 символов, отображается `14-14-14-14`)

Payload кода = 35 байт → Crockford base32 без `I L O U` (алфавит
`0123456789ABCDEFGHJKMNPQRSTVWXYZ`), ровно **56 символов** (35·8 = 280 бит =
56·5, паддинг-бит нет — кодирование каноническое, обратимое побайтово),
визуально группами `XXXXXXXXXXXXXX-XXXXXXXXXXXXXX-XXXXXXXXXXXXXX-XXXXXXXXXXXX`
(14-14-14-14).

| Байт | Длина | Поле | Правило |
|---|---|---|---|
| 0 | 1 | ver | `0x01` |
| 1 | 1 | index | `0x01..0x0C` (номер кода x) |
| 2..33 | 32 | share | `share[index] = (P_1(x), …, P_32(x))` из C1 (весь share, целиком) |
| 34 | 1 | fletcher8 | Fletcher-8 по байтам 0..33 |

Код несёт весь share осознанно: реконструкция должна быть возможна по кодам,
переписанным с бумаги, без какого-либо реестра соответствий «код → байты».
(Сравнение с Joplin/Standard Notes: наши коды длиннее их токенов по этой же
причине.)

Нормализация ввода: upper; выбросить всё, кроме символов алфавита; длина
обязана стать ровно 56; fletcher8 должен сойтись; index ∈ 1..12 и уникален
среди поданных кодов. Любое нарушение — `KitError("bad code")` (без деталей).

## Часть D. Хэндшейк keycheck (повтор для точности)

| Артефакт | Формула | Где хранится |
|---|---|---|
| keycheck / kit_fp | `HMAC-SHA256(MK, "pn/v1\|kit\|kcheck\|" + lowercase(email))[:16]` | сервер `User.kit_fp`; пересчёт на клиенте из MK |
| FK | `HKDF-SHA256(Argon2id(KitKey, salt_D1, 65536/3/1/32B), salt="pn/kit", 32B)` | только память клиента |
| AAD файла | `"PNRK1" \|\| lowercase(email)` | — |

---

## Часть E. Угрозы: от чего kit НЕ защищает

1. **Компромат целиком**: файл + (слова | 4 кода) у злоумышленника = полный
   доступ. Слова эквивалентны KitKey (D2) — «файл + слова» не сильнее
   «файл + 4 кода». 12 кодов защищают от *случайной* потери, не от
   целенаправленного сбора ≥4.
2. **Легитимная смена пароля не ротирует MK** — скомпрометированный ранее kit
   остаётся валидным forever, пока пользователь не выполнит «пересоздать
   комплект» (а ротация MK целиком = перешифрование всех DEK — вне scope).
3. **Потеря файла безвозвратна** при любом числе кодов (коды дают KitKey, но
   sealed-MK лежит только в файле; salt/структура файла нужны). Хранить «только
   коды» — гарантированная потеря.
4. **Online-угрозы**: keycheck — не пароль; но `recovery-reset` — новый
   surface DoS/email-enumeration (5/час/IP; email-suggestions нет — при
   неизвестном email и при неверном keycheck один и тот же 403).
5. Сервер по `kit_fp` не различает комплекты между собой (HMAC-ключ = MK) и
   ничего не узнаёт о MK/KitKey; но факт «у аккаунта есть kit» — метаданные.
6. Фишинг нового «легитимного» клиента, который украдёт MK после открытия
   kit, криптография не отменяет.
7. Бэкапы: Litestream не помогает восстановить MK — E2EE граница сохранена.

---

## Часть F. Миграции сервера (список)

1. `server/core/models.py`: в `User` добавить
   `kit_fp = BinaryField(null=True, blank=True)` (16B),
   `kit_created_at = DateTimeField(null=True, blank=True)`,
   `kit_updated_at = DateTimeField(null=True, blank=True)`.
2. `makemigrations` → `0006_recovery_kit.py` (три AddField, все nullable —
   reversible, без data-migration).
3. `serializers.py`: `RegisterIn.kitFp = CharField(required=False, allow_blank=True, default="")`
   (hex 32). Новый `RecoveryResetIn`: email, keycheck (hex 32), password
   (тот же валидатор пароля, что RegisterIn), kdfParams, verifier (hex).
4. `views.py`: register — приём kitFp (валидация hex/16B, иначе поле
   проигнорировать и ответить 400 — строгость как verifier);
   новый `GET /api/auth/kit-status?email=` (без auth: `{"created":bool,
   "createdAt":iso|null}`) и `POST /api/auth/recovery-reset` (D4: ретейл 5/3600,
   `constant_time_equals`, атомарная смена + отзыв сессий, аудит).
   `PUT /api/auth/kit` (auth) — ротация fingerprint.
5. `urls.py`: три маршрута. Админка: поля kit_* read-only в списке User.

---

## Часть G. Чеклист реализации (по файлам)

| Файл | Что |
|---|---|
| `docs/RECOVERY_KIT_DESIGN.md` | этот документ (заморожен) |
| `pn-core/py/pncore/kit.py` | Argon2-соль kit, FK, seal/open `.pnkit`, Shamir enc/dec (GF(2^8)), кодовый алфавит/Fletcher, keycheck, генерация комплекта, legacy-migrate; экспорт `vectors_gen_kit()` |
| `pn-core/py/pncore/wordlist256.py` | 256 слов (первые 256 BIP-39 EN) байт→слово |
| `pn-core/py/pncore/cli.py` | команды `register`, `kit-open <file> (--words\|--codes ...) [--out mk]`, `kit-migrate <legacy.json>` |
| `pn-core/py/pncore/tests/test_kit.py` | юнит + чтение общих векторов |
| `pn-core/dart/test/fixtures/kit_vectors.json` | общий fixture (генерирует py) |
| `pn-core/dart/lib/src/kit.dart` | порт: seal/open, Shamir, коды, wordlist, keycheck |
| `pn-core/dart/lib/src/gf256.dart` | GF(2^8) mul/inv/Lagrange |
| `pn-core/dart/lib/pncore.dart` | export kit.dart |
| `pn-core/dart/test/kit_test.dart` | прогон общих векторов, round-trip, tamper |
| `server/core/models.py` + `server/core/migrations/0006_recovery_kit.py` | поля + миграция |
| `server/core/serializers.py`, `server/core/views.py`, `server/core/urls.py`, `server/core/tests/*` | kitFp, kit-status, recovery-reset, ротация kit + тесты |
| `client/lib/crypto/kit.dart` | обёртка pncore-kit + экспорт/шаринг файла, показ кодов |
| `client/lib/ui/screens/kit_screen.dart`, `client/lib/ui/screens/recover_screen.dart`, `client/lib/ui/screens/login_screen.dart` (ссылка), `client/lib/state/api_provider.dart` (эндпоинты) | UX D6 |

## Часть H. Тест-план по 6 suites

- **pncore-py (+~20)**: seal/open round-trip; wrong FK→KitError; tamper
  каждого поля заголовка; AAD-email mismatch; Shamir: любые 4 из 12 → KitKey,
  3 кода → нет; дубликат x; Fletcher reject; кодовая нормализация (case/дефисы);
  keycheck; legacy-migrate; регресс common-векторов нет.
- **pncore-dart (+~10)**: все векторы `kit_vectors.json`; GF(256) инварианты;
  round-trip.
- **flutter (+~5)**: сборка kit.dart-обёртки (memStore-паттерн MkSession);
  экран кодов рендерит 12 кодов/гейт-чекбокс; RecoverScreen валидация полей;
  share-экспорт пишет корректные байты файла (golden по .pnkit из векторов).
- **server (+~10)**: register с/без kitFp (400 на битый hex); kit-status
  created true/false/unknown-email (одинаковый 403-подобный ответ recovery при
  unknown email); recovery-reset: верный keycheck → пароль/verifier заменены,
  ВСЕ DeviceSession отозваны, audit; неверный keycheck → 403 без деталей;
  ретейл 6-я попытка → 429; kit_fp=null → 403.
- **mcp (0 новых)**: регресс — envelope/форматы не затронуты; прогон как есть.
- **vitest/pwa (+~4)**: парити декодера кода (алфавит Crockford-noILOU, длина
  56, Fletcher, детерминированный reject) на векторах из того же fixture
  (файл fixture копируется/читается из pn-core); полный wizard PWA — вне scope.

Порог: baseline 55/105/64/29/29/50 не должен упасть; новые числа фиксируются
в отчёте M-итерации.
