# Handoff — форк PersonalNotes на macOS

Дата: 2026-12-09. Для: инженер/агент, начинающий порт с нуля.
Репозиторий-источник: https://github.com/mikkato/PersonalNotes (`main` = `85b4e72`, тег `v2.0.0`).
ТЗ: `docs/macos-port-ТЗ.md` (читать первым; этот файл — операционный контекст).

## 0. Что уже готово на момент передачи
- Android-клиент стабилен и опубликован (v2.0.0; Latest на GitHub Releases). Все крипто/синк/UI-контракты заморожены на этом состоянии — **порт не должен менять формат данных**.
- Кодовая база: Flutter/Dart ~15.7k строк (`client/`), криптоядро — отдельный пакет `pn-core/dart` (чистый Dart, 41/41 тестов), прод-версия ядра зеркало на Python (`pn-core/py`) — полезно для отладки синк-контейнера вне клиента.
- Платформенных директорий в проекте ровно ноль, кроме `android/`. `flutter create --platforms=macos .` из `client/` создаст `macos/`.

## 1. Карта Android-слоя, который надо повторить на Swift
| Канал/класс | Файл | Что делает | macOS-эквивалент |
|---|---|---|---|
| `pn/device` | `android/.../MainActivity.kt` | детект «устройство блокировалось/разблокировалось на паузе», прочее — см. список `case` в обработчике | `NSDistributedNotificationCenter` `com.apple.screenIsLocked/Unlocked` |
| `pn/log` | `PnLog.kt`, `PnApp.kt` | native crash-дамп в Downloads **до** старта Flutter; `listCrashes`; disk writer debounce+немедленный дамп | `NSSetUncaughtExceptionHandler`+signals; тот же путь `~/Downloads/PNote-log.txt` |
| `pn/speech` | `speech/WavRecorder.kt`, `SpeechEngine.kt`, `VoskEngine.kt`, `SpeechChunker.kt`, `SpeechCatalog.kt`, `WavFormat.kt` + `com.k2fsa.sherpa.onnx.*` | офлайн-диктовка (Vosk/sherpa-onnx), приватность: всё локально | M4: sherpa-onnx macOS dylib; до этого — graceful «недоступно» |
| `FlutterApplication` | `AndroidManifest.xml`, `PnApp.kt` | ранний crash-hook | `main.swift` AppKit-хуки до `run()` |
| WorkManager | `MainActivity.kt` + Dart `initWorkManager()` | фоновый синк-изолят | таймер-цикл (см. ТЗ §3.5); точка входа `syncNowBackgroundStatus` (`lib/sync/orchestrator.dart`) уже изолирована try/catch |

Dart-точки, где платформенное ветвление уже есть (править минимально):
`main.dart:77` (attachDiskWriter+importNativeCrashes — включать на macOS), `shell.dart:153`, `providers.dart:84`, `orchestrator.dart:157`, `db/database.dart`, `crypto/session.dart` (encryptedSharedPreferences — на macOS это keychain из коробки flutter_secure_storage_macos).

## 2. Крипто/данные — инварианты (ломать нельзя)
- MK = аргонут(`storage name` + мастер-пароль); `storage name` участвует в шифровании — онбординг-экран это показывает. Совпадение имени хранилища обязательно для чтения чужой базы с Диска.
- Контейнер на Яндекс.Диске: **`app:/PersonalNotes.pnote`** (в корне app-папки, НЕ в подпапке). Контракт `pnsha` = download-хеш (см. `docs/yandex-disk-api.md` и историю v1.9.4: доверять custom-property нельзя).
- Tombstones/`meta_dirty` — пережить рестарт в середине цикла (regression-тесты `zombie_tombstone_v193_test`, `zombie_midcycle_v194_test` обязаны проходить и в порте).
- API-ключ LLM: только secure storage; в AppLog не писать никогда.
- Recovery Kit (.pnkit) — share_plus; на macOS если share_sheet неудобен — NSSavePanel, формат файла не менять.

## 3. Секреты/доступы (не в репо, получить у владельца)
- Яндекс.Диск OAuth-токен для integration-прогона — вне репо (исторически лежал в scratch-файле `.hermes` на машине владельца, `{\"t\": ...}`).
- Ключ подписи Android (`client/android/*.jks`, `key.properties`) для macOS **не нужен**; для macOS-артефактов — Developer ID сертификат + notarytool API-key (у владельца проверить наличие Apple Developer).
- GitHub `gh` уже авторизован под mikkato на машине владельца (release-цикл: коммит+тег → `gh release create` → upload → **верификация скачиванием обратно с проверкой sha256** — конвенция проекта).

## 4. Тулчейн и команды
- Flutter 3.50.x (Android-сборки шли на 3.50.2), Java 21 для Android-части (не нужна в порте).
- Тесты: `flutter test` в `client/` (175/175 зелёные на v2.0.0). drift-тесты требуют нативную sqlite3 в cwd (на macOS есть из коробки — на Windows их не гоняли).
- pncore-dart: `cd pn-core/dart && dart test`.
- Сборка порта: `flutter build macos --release` → `build/macos/Build/Products/Release/`.
- Статус-кво analyze: 0 errors; info/warning — не раздувать.

## 5. Первые шаги форка (рекомендация)
```bash
git clone https://github.com/mikkato/PersonalNotes && cd PersonalNotes/client
flutter create --platforms=macos .
flutter build macos --release   # M0: ждём падений на каналах pn/* — это инвентарь
```
Дальше по этапам M1→M3 из ТЗ. Каждый этап — зелёные 175 тестов + новый contract-тест на отсутствие нативного плагина.

## 6. Известные грабли (свежие, из истории релизов)
- NavigationRail: не делать авто-варианты rail по ориентации — ломалось дважды (v1.9.22/23 откачены); ширины панелей — пользовательские, `lib/ui/pane_widths.dart` (DragDividerV + SharedPreferences `layout.railW/midW`) — на десктопе это ключевой UX, не упрощать.
- Фоновый isolate без FlutterError/PlatformDispatcher-хуков роняет весь процесс (краш-фикс v1.9.14) — переноси эту дисциплину в macOS-таймер-цикл.
- «Залипание» контента в переиспользуемых pane — всегда ключ по id (`ValueKey('pane-editor-…')`).
- LiteLLM OpenAI-API — только под `/v1`; клиент имеет base±/v1-фолбэк (`llm_client.dart`), TLS-проверка эндпоинта намеренно отключена на клиентах (фикс Huawei v1.9.19) — на macOS решить сознательно и записать решение (вероятно, включить обратно).
- Релизный цикл: rel-ноут с sha256 APK **до** тега; подпись v1 обязательна только для EMUI (Android) — для macOS своя схема (§3.6 ТЗ).

## 7. Контакты/процесс
- Публикация форка — отдельный репозиторий (не пушнуть в основной: релизный канал Android = контракты для пользователей).
- **КРИТИЧНО для релизного цикла macOS (инцидент 2026-12-14):** Android-клиент ищет обновления через GitHub `releases/latest` и берёт оттуда `.apk`. macOS-релизы в том же репо ОБЯЗАТЕЛЬНО публиковать только с `--prerelease` (или сразу после: `gh release edit <macos-тег> --prerelease`), иначе свежий macOS-релиз перехватывает бейдж Latest и Android-смартфоны перестают видеть обновления (молча — `.apk` в чужом релизе не находится). Проверка: `curl -s https://api.github.com/repos/mikkato/PersonalNotes/releases/latest` должен отдавать Android-тег с ассетом `app-release-*.apk`.
- Вопросы по формату данных/ядру — владелец: GitHub mikkato; по криптоконтактам — только через владельца, значения секретов в чат/репо не попадают никогда.
