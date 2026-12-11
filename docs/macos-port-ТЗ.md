# ТЗ — порт PersonalNotes на macOS

Версия документа: 1.0 (2026-12-09). База: `main` == `v2.0.0` (`85b4e72`).
Целевая платформа: macOS 13+ (Universal: arm64 + x86_64). Референс-устройства пользователя: Apple Silicon Mac.

## 1. Цель
Полноценный десктопный клиент PersonalNotes (E2EE-заметки) поверх существующей Flutter-кодовой базы: те же форматы данных, та же криптография, та же синхронизация с Яндекс.Диском — полная совместимость с Android-клиентом 2.0.0 (общий контейнер `PersonalNotes.pnote` на Диске, общая база перетаскивания без конвертации).

**Не является целью:** App Store-песочница на первом этапе (кастомный build + прямая загрузка), iOS/iPadOS, виджеты, автостарта нет в scope v1.

## 2. Что переиспользуется без изменений (~95% Dart-кода, ~15.7k строк)
| Модуль | Путь | Статус на macOS |
|---|---|---|
| Криптоядро (AES-GCM, MK из пароля+storage name) | `pn-core/dart` (чистый Dart) | ✅ как есть |
| БД drift/sqlite3 | `lib/db` | ✅ sqlite3_flutter_libs работает на macOS |
| Синхронизация/оркестратор/Yandex.Disk-транспорт | `lib/sync` | ✅ чистый Dart (кроме connectivy-гейта, §4.3) |
| UI (3-pane shell, редактор re_editor, темы, снейки) | `lib/ui`, `lib/theme` | ✅ + десктопные доработки §5 |
| Состояние/провайдеры | `lib/state` | ✅ |
| LLM-клиент (LiteLLM /v1) | `lib/llm` | ✅ |
| Импорт/экспорт, Recovery Kit | `lib/import`, `lib/export` | ✅ (share_plus → NSSavePanel-фолбэк при нужде) |
| Логи AppLog | `lib/util/applog.dart` | ✅ память+колбэки; disk writer — §4.2 |

## 3. Платформенный слой: переписать на Swift
Существует только `android/`. Нужен `macos/` (`flutter create --platforms=macos .`).
Контракт каналов — строго по Android-реализации (`MainActivity.kt`, `PnLog.kt`, `speech/*`), чтобы Dart-код не ветвился:

### 3.1 `pn/device` (MainActivity.kt → `MainFlutterWindow.swift`)
- `wasUnlockedSincePause` (или аналог из Kotlin): детект блокировки экрана macOS — `NSDistributedNotificationCenter` на `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`; семантика «телефон блокировали и разблокировали, пока приложение на паузе» → экран разблокировки приложения.
- Плюс `pn/device` из `local_storage.dart` — сверить метод-list с Kotlin перед портом.

### 3.2 `pn/log` (PnLog.kt → Swift)
- `writeDump(path)` — файловый журнал в `~/Downloads/PNote-log.txt` (та же политика: debounce+немедленный дамп).
- native-краш-дамп: NSSetUncaughtExceptionHandler + signal handler → `~/Downloads/PersonalNotes-crash-<ts>.txt`; `listCrashes`-метод для поднятия прошлых крашей (Dart `AppLog.importNativeCrashes()` уже вызывает канал — сделать no-op-safe).

### 3.3 `pn/speech` (speech/* Kotlin, ~8 файлов → решение на выбор)
Диктовка Vosk/sherpa-onnx — Android-only. Варианты (по приоритету):
- **A (рекомендуется v1):** временно отключить STT на macOS — Dart `stt.dart` уже проверяет канал; добавить graceful «недоступно на этой платформе» в `stt_settings_screen.dart`.
- B: sherpa-onnx macOS dylib (официальные prebuilt .a/.dylib для arm64/x86_64) через Swift Package — тот же Vosk/sherpa-пайплайн, модели из `assets`/каталога загрузки.
- C: SFSpeechRecognizer — НЕТ (звук/текст уходит в Apple; нарушает приватность-контракт «звук и текст не покидают устройство»).

### 3.4 Биометрия `local_auth`
`local_auth: 2.3.0` поддерживает macOS (Touch ID через LAContext, `kSecAccessControlBiometryCurrentSet` в flutter_secure_storage_macos). Проверить: `BiometricUnlock` + keychain-атрибуты; на Mac без Touch ID — graceful fallback только мастер-пароль.

### 3.5 Фоновые задачи
`workmanager` не поддерживает macOS. В `orchestrator.dart` Android-путь (`syncNowBackgroundStatus` + инициализация WorkManager) оставить под `Platform.isAndroid`; на macOS — таймер-цикл в изоляте/приложении (синк по таймеру, пока процесс жив) + опционально `NSBackgroundActivityScheduler` позже. Точка входа `syncNowBackgroundStatus` уже обёрнута в try/catch (v1.9.14) — переиспользовать.

### 3.6 Обновление приложения
Android-цикл (GitHub APK → установщик) на macOS нерелевантен:
- v1: `UpdateController` на macOS показывает «доступно X — скачать с GitHub» (открытие URL релиза через `url_launcher`/`NSWorkspace`), Tile остаётся с понятным текстом.
- v2 (отдельный эпик): Sparkle (appcast в GitHub Releases).
- Подпись: Apple Developer ID + notarization (`codesign -s "Developer ID"`, `notarytool`); для личных сборок допустим unsigned + `xattr -d com.apple.quarantine` — задокументировать.

### 3.7 Уведомления/прочее
- `open_filex` (открыть APK) на macOS — не нужен (см. 3.6).
- `connectivity_plus` — работает; `connectivityWatch` уже Android-гейтится (`providers.dart:84`) — при желании включить и на macOS.

## 4. Правки в Dart-коде (минимальные)
1. Все ветки `Platform.isAndroid` оставить, добавить недостающие macOS-поведения там, где «else» сейчас implicit-iOS (в коде iOS нет — `else` = «не Android»): `main.dart:77` (disk writer — включать и на macOS через тот же канал), `shell.dart:153`, `orchestrator.dart:157`.
2. `db/database.dart` — проверить путь БД на macOS (path_provider даёт `~/Library/Application Support/…`; НЕ менять layout существующей Android-БД — совместимость только через sync-контейнер).
3. Глобальные хоткеи (опционально, приятно на десктопе): Cmd+N — новая заметка, Cmd+F — поиск, Cmd+B/I — жирный/курсив в редакторе.
4. Меню приложения (PlatformMenuBar): О программе, Настройки (Cmd+,), Обновить…, экспорт Recovery Kit.

## 5. UI под десктоп
- 3-pane оболочка уже включается при ≥600dp — окна по умолчанию 1280×800, minWidth 900; перетаскиваемые разделители панелей (v1.9.24) работают с мышью «из коробки» (MouseRegion resize-курсор уже есть).
- Тайтл-бар: встроить заголовок в строку окна (`titleBarStyle: hidden` + `NSWindowToolbarStyle` по вкусу) — минимально можно стандартный.
- Контекстные кнопки мыши в списках заметок — v2.

## 6. Приватность/крипто-контракты (НЕ нарушать)
- Звук/текст диктовки не покидают устройство (см. 3.3-C запрет).
- API-ключ LLM — только `flutter_secure_storage`, никогда в AppLog/SharedPreferences (правила v1.9.x в силе).
- Мастер-пароль/MK — только keychain (secure storage) + аргонут-производная в pncore; на macOS биометрия — only-or-пароль, не замена MK.
- Никаких секретов в репо — Push Protection активна.

## 7. Тесты и приёмка
- Портать/добавить: `test/macos_channel_contract_test.dart` — Dart-сторона каналов при отсутствии native-реализации не падает (MissingPluginException guard).
- Прогон существующих 175 тестов без изменений — обязательное условие мержа.
- Ручная приёмка: онбординг → мастер-пароль → синк с Диком против Android-устройства (двусторонние правки без конфликтов, tombstones не воскрешают) → блокировка экрана macOS → разблокировка → экран Unlock → биометрия Touch ID → фоновый синк при свёрнутом окне.
- CI: `.github/workflows/test.yml` + job `macos-build` (`flutter build macos --release`), артефакт .dmg/.zip.

## 8. Этапы
1. **M0 (0.5 дня):** `flutter create --platforms=macos`, сборка «as-is», инвентарь падения каналов (speech/log/device), feature-flags платформ.
2. **M1 (2–3 дня):** `pn/device` lock-детект + `pn/log` + secure storage/biometrics; онбординг и основной флоу работают.
3. **M2 (1–2 дня):** фоновый синк таймером, update-tile с ссылкой на релиз, меню/хоткеи.
4. **M3 (1 день):** подпись Developer ID + notarization (при наличии сертификата), CI-джоба, .dmg.
5. **M4 (опция):** sherpa-onnx macOS для диктовки; Sparkle.

## 9. Риски
- Touch ID + flutter_secure_storage на некоторых Mac: ключи, созданные до смены отпечатка, инвалидируются — предусмотреть «перебиометрить» (rekey secure-часть без смены MK).
- App Sandbox (если включать позже): сетка в entitlements, Downloads-файл журнала потребует `com.apple.security.files.downloads.read-write` или перенос в Application Support.
- sherpa-onnx macOS — размер бандла (+~60 МБ dylib+модели); решение отложено в M4.
