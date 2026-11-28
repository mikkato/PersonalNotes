# PersonalNotes Android (Flutter) — дизайн-бриф UI (best practices 2025–2026)

Дата: 2026-11-28. Мобильный/Android-дополнение к `UI_BEST_PRACTICES.md` (PWA/desktop) — общие токены, семантика цвета, Markdown-редактор, E2EE-UX, поиск и конфликты см. ТАМ, не дублируем; здесь только Android-специфика. Привязка к SPEC: §2.1 (список/редактор/теги/папки/pin/sort), §2.2 (offline/FAB-нет-синка), §2.3 (untitled), §4 (Flutter, targetSdk 35, drift+FTS5, workmanager). Целевые устройства: phone 360–412dp width → laptop-class (desktop-ветка уже в PWA-брифе). Замороженные решения помечены **FROZEN**.

---

## 1. Material 3 в Flutter

1. **`useMaterial3: true` без вариантов** — в Flutter ≥3.16 M3 включён по умолчанию; миграция на M3 Expressive (Android 16, май 2025) идёт через обновление Flutter, не через ручной редизайн — не форкать компоненты под Expressive-формы, ждать официальные виджеты [1][2]. Единственные оверрайды темы: `ColorScheme`, `TextTheme`, `NavigationBar/Rail theme`, форма FAB (скругление 16dp) — всё остальное дефолт M3.
2. **Seed и DynamicColor**: на Android 12+ (API 31+) брать системную палитру обоев через `DynamicColorBuilder` (Material You): dynamic-схема когда пользователь не выбрал accent вручную; наш seed `#2F6FED` (совпадает с `--accent` PWA-брифа — `ColorScheme.fromSeed(seedColor: ...)` гонит его через tonal-palette и даёт корректные light/dark роли surface/primary) [3][4]. Пользовательский override accent (палитра 6–8 как в PWA-брифе) отключает dynamic — чекбокс «Как в системе» в настройках, дефолт вкл на Android 12+, выкл ниже [3]. Harmonization: кастомные цвета (цвета папок/тегов) при dynamic-схеме глушить к primary через `TonalPalette.of(seed).in...` — simplest: держать цвета папок из фиксированной 8-палитры, не генерить [4].
3. **Адаптивная навигация (для планшета/складок; phone = всё равно один стек)**: правило M3 window size classes: `<600dp` → `NavigationBar` (bottom), `600–840dp` → `NavigationRail`, `≥840dp` → двухпанельный list-detail (`NavigationSplitView`-аналога в Material-виджетах Flutter нет — собирать `Row(list; detail)` самому или `material_layout`/`adaptive_scaffold`-пакет; freeze — свой `Row` на `LayoutBuilder`, без пакета) [5][6][7]. Порог ровно 600dp логических пикселей, `MediaQuery.size.width`, не тип устройства [5]. Для нашего MVP на телефоне навигации в bottom-bar нет вовсе (один список) → `NavigationBar` не нужен даже на 600dp: rail появляется только для «Папки/Теги/Корзина» как secondary-панель (см. §3).
4. **Токен-маппинг light/dark/AMOLED** (значения цвета — из токенов PWA-брифа, здесь только соответствие ролям M3):

| наш токен | роль M3 в Flutter | light | dark | AMOLED |
|---|---|---|---|---|
| --canvas | `scaffoldBackgroundColor` | #f7f7f5 | #17171a | **#000000** |
| --surface | `surfaceContainerLow` | #ffffff | #1e1e22 | #0c0c0e |
| --surface-raised | `surfaceContainerHigh` (bottom sheet: `surfaceContainerLow` + drag handle) | #ffffff | #26262b | #161619 |
| --text-primary | `onSurface` | #1c1c1e | #e6e6e9 | #dedee2 |
| --text-muted | `onSurfaceVariant` | #8e8e93 | #71717a | #6b6b73 |
| --border | `outlineVariant` | #e2e2df | #2e2e34 | #212126 |
| --accent | `primary` | #2f6fed | #5b8def | #5b8def |
| --danger | `error` | #d64545 | #e06c6c | #e06c6c |

  AMOLED-специфика на Android OLED: канвас строго `#000` (пиксели выключены), elevated-поверхности поднимаются светлотой, **не** `elevation`-тенями (в тёмной M3-схеме elevation overlay и так светлее; на AMOLED заменить surface-роли таблицей выше через `surfaceTintColor: Colors.transparent` + явные container-цвета) [8]. Текст никогда `#FFFFFF` (≤#E6E6E9 — halation на OLED). Статичные крупные поверхности (панели списка) не заливать чистым белым в light-теме — выгорание; battery-аргумент AMOLED преувеличен, позиционировать как комфорт глаз [8]. Переключатель темы Auto/Light/Dark/AMOLED = `ThemeMode` + `platformBrightness` (MaterialApp `themeMode`), AMOLED — отдельная `ThemeData.dark()` с заменой surface-ролей, не отдельный brightness. `SystemChrome.setSystemUIOverlayStyle` — контраст иконок статуса-бара по теме; статус-бар прозрачный (`SystemUiOverlayStyle(statusBarColor: Colors.transparent)`) — обязательное следствие edge-to-edge §2.6.
5. **Dynamic color ≠ AMOLED**: при dynamic-схеме AMOLED-режим перекрывает surface-роли локально (перечисленные container-цвета форсируем чёрными, primary берём из dynamic-схемы) — иначе `#000` теряется за system-neutral surface. **FROZEN**.

Ссылки: [1] m3.material.io (Expressive, 2025) [2] dezeen.com/2025-05-28 google material expressive [3] neemii.dev/blog/flutter-material-3-theme-colorscheme + asoasis.tech/articles/2026-09-28…flutter-material-you-dynamic-colors [4] asoasis.tech harmonization [5] docs.flutter.dev/ui/adaptive-responsive/general [6] codelabs.developers.google.com/codelabs/flutter-animated-responsive-layout (порог 600, NavigationRail leading-FAB, groupAlignment -0.85) [7] pub.dev/packages/material_layout [8] xda-developers.com/amoled-black-vs-gray-dark-mode + m3.material.io dark theme elevation.

---

## 2. Мобильные UX-паттерны заметок

### 2.1 Плотность списка на 360–412dp
**FROZEN**: `ListView.builder` + `SliverList`, строка = 3-строчный паттерн как в PWA-брифе, но мобильные размеры: высота **68dp** (3-строчный режим: заголовок 15sp/w600 → превью 13sp `onSurfaceVariant` maxLines:2 → мета 12sp дата+теги), компактный режим **40dp** (1 строка + дата справа, `ListTile dense`). Отступы горизонтальные **16dp** (M3 gutter для compact), между секциями pinned — sticky header `SliverPersistentHeader` 32dp «Закреплённые». Preview-строки = настройка из SPEC §2.1 (0/1/2). Разделители — `Divider` 1px `outlineVariant` между строками (не карточки, без теней — тот же принцип что PWA-бриф §1). При textScaler >1.3 компактный режим автоматически растягивается по тексту (высота не фиксирована жёстко: `ConstrainedBox(minHeight:)`, не `SizedBox(height:)`) — иначе обрезание на 200% [9].
Pinned-заметки — секция сверху (не отдельный экран, как PWA-бриф). Бейдж «untitled» (SPEC §2.3): italic `Без названия`, `onSurfaceVariant` [SPEC §7].
Поиск: `SearchBar` M3 (height 56dp) в шапке → полноэкранный search-результат (`SearchAnchor`), дебаунс 120ms как в PWA-брифе §3.

### 2.2 Swipe-действия
**FROZEN**: `flutter_slidable` (поддерживается, переживает removal из списка корректно при `SlidableAutoCloseBehavior`) — НЕ `Dismissible`: нам нужны два действия вправо/влево с частичным свайпом, у Dismissible только dismiss [10][11].
- Свайп **влево** (дальше от края): архив? — архива в v1 нет (SPEC) → **в корзину** (красный `errorContainer`, иконка delete_outline, полное свайп-смещение = мгновенный dismiss + undo-Snackbar 5s, как Gmail/Simplenote) [12].
- Свайп **вправо**: **pin** (нейтральный `secondaryContainer`, toggle, без dismiss, отпружинивает обратно + `HapticFeedback.mediumImpact`).
- Свайп-действие не должно быть единственным путём: все дублируются в long-press-меню/контекст-баре (доступность, WCAG 2.1.1-equivalent) [12].
Undo Snackbar: `SnackBar(action: TextButton «Отменить»)`, duration 5s, bottom (над NavigationBar-зоной), position floating, behavior: showAndSnap [SPEC §2.1 trash].

### 2.3 Long-press multi-select
**FROZEN**, канон Android CAB (contextual action bar — long press = выделение, НЕ контекстное меню; правило Android с 3.0, соблюдается Simplenote/Joplin/Gmail) [13][14][15]:
- long-press строки → выделение (галочка-чекбокс слева анимируется, строка `primaryContainer@8%`), AppBar превращается в contextual-бар: `← | N выбрано | pin | папка | теги | удалить` (`IconButton`s, tooltip обязателен).
- в режиме выделения: тап = toggle, свайпы и pull disabled, long-press на второй строке = drag-range selection (от предыдущей выделенной до текущей).
- действия: pin/unpin, «Переместить в папку…» (bottom sheet §2.4), «Теги…» (bottom sheet), «В корзину» (undo-Snackbar, пачкой), «Восстановить» в корзине.
- выход: ← / Esc-эквивалент / очистка выделения.
- Joplin-урок: в multi-select режиму чинить визуал строки (баг #15990) — тестировать 3-строчную строку с чекбоксом на 360dp (чекбокс 48dp hit, текст не должен залазить) [16].

### 2.4 Bottom sheet против dialog
Правило M3: на мобильном выбор/дополнительные действия — **modal bottom sheet**, диалог — только подтверждение критичного/короткий вопрос с 2 действиями [17][18]:
- выбор папки, выбор/добавление тегов, сортировка (6 вариантов SPEC §2.1), «Ещё»-меню заметки → `showModalBottomSheet` (`useSafeArea: true`, `showDragHandle: true`, скругление верхних углов 28dp M3, стартовая высота по контенту, max 50% экрана; список папок-деревом — в sheet с отступом-вложенностью 16dp/уровень, счётчики справа).
- подтверждение «Очистить корзину», «Выйти без сохранений?» → `AlertDialog` (заголовок 16sp/500, действия справа, danger-действие text-стилем `error`).
- long-press вне режима выделения в Joplin скрывает действия — наш ответ: long-press всегда входит в выделение (см. 2.3), контекст-меню доступно через иконку ⋮ в строке-редакторе и в contextual-баре [15].

### 2.5 Back-жест и predictive back
**FROZEN**: `android:enableOnBackInvokedCallback="true"` в manifest; Flutter ≥3.24 отдаёт predictive-back-анимацию страницы из коробки (`PredictiveBackPageTransitionsBuilder` — дефолт Android-перехода с Flutter 3.32+) [19][20]. Все перехваты back — **только** через `PopScope(canPop:false, onPopInvokedWithResult)` (никогда не `WillPopScope` — удалён):
- редактор: back = сохранить+pop (async-flush outbox не блокирует: persist локально мгновенно, pop сразу, push доедет фоном — SPEC §2.2 «без кнопки sync»); никогда не держать пользователя на экране «сохраняем».
- multi-select активен → back снимает выделение (canPop:false пока selection не пуст).
- search открыт → back закрывает search, не экран.
- UnlockGate → back на гейте = выйти из приложения (`SystemNavigator.pop`).
Свайп-back справа/слева не подавлять нигде, кроме редактора с unsaved-сохранением (и там он работает — просто сначала save).

### 2.6 Keyboard и редактор
- `Scaffold.resizeToAvoidBottomInset: true` (дефолт) — редактор на весь экран, TextField растягивается, список строк уходит [21].
- Панель markdown-тулбара (B/I/list/checkbox/тег) — **над клавиатурой**: контейнер с `Padding(bottom: MediaQuery.viewInsetsOf(context).bottom)` и `AnimatedContainer`/`AnimatedPadding` на 150ms ease-out, либо пакет `keyboard_actions` (inflate viewInsets на высоту тулбара) — **FROZEN**: свой `AnimatedPadding` (проще, без зависимости; тулбар = горизонтальный ` SingleChildScrollView` `IconButton` 40dp icon / 48dp hit) [22].
- Заголовок (первая строка): `TextInputAction.done` + `onSubmitted` = focus → тело заметки (не закрытие клавиатуры — iOS/Dynamic-Type-аналог «following» нет, done→next экранов не существует; done на теле = `TextInputAction.newline`, многострочный ввод обязателен) [SPEC §2.1].
- `ScrollView` редактора: `resizeToAvoidBottomInset` + `reverse:false`, автоскролл к курсору — Flutter делает сам (`EditableText`); не оборачивать редактор в `Column` с фиксированной высотой.
- Тест-кейс: Gboard 6-рядовый + режим одной руки на 360×640dp — тулбар и FAB не должны перекрывать последнюю видимую строку.

### 2.7 Edge-to-edge (Android 15/16 — обязательно)
targetSdk 35 = **принудительный edge-to-edge**; на Android 15 ещё можно opt-out стилем, на Android 16 opt-out удалён — Flutter ≥3.27 таргетит 35 по умолчанию, мигрировать сейчас, opt-out не использовать [23][24]. Правила:
- контент под систем-барами, отступы через insets: корневой `Scaffold` сам травит `SafeArea`-логику appBar/bottomNavigationBar; кастомные нижние элементы (тулбар редактора, SnackBar-зона, FAB) — `MediaQuery.viewPaddingOf(context).bottom` (не `padding` — не исчезает при скрытых нав-барах) [24][25].
- `SafeArea` оборачивает body где нет Scaffold-слотов; не оборачивать весь Scaffold (двойные отступы; SafeArea идемпотентен вложенно) [25].
- drag-handle bottom sheet, нижняя кнопка «Готово» — ≥ `viewPadding.bottom + 8dp`.
- статус-бар прозрачный, иконки через `SystemUiOverlayStyle` по brightness темы.

Ссылки §2: [9] docs.flutter.dev/release/breaking-changes/android-14-nonlinear-text-scaling-migration [10] pub.dev/packages/flutter_slidable [11] medium.com/@sajjadmakman flutter-package-of-the-day-slidable [12] material design swipe gestures + simplenote forums «delete» [13] developer.android.com design patterns/selection (CAB, long press = selection exclusively) [14] forums.simplenote.com «long press to select» [15] discourse.joplinapp.org/t/mobile-sidebar-navigation-review (жалобы: действия скрыты long-press, сортировка-поповер) [16] joplinapp.org/help/about/changelog/android (#15990) [17] m3.material.io/components/bottom-sheets [18] m2.material.io/components/sheets-bottom (mobile-only, альтернатива меню/диалогам) [19] docs.flutter.dev/platform-integration/android/predictive-back [20] docs.flutter.dev/release/breaking-changes/default-android-page-transition [21] api.flutter.dev resizeToAvoidBottomInset [22] pub.dev/packages/keyboard_actions [23] docs.flutter.dev/release/breaking-changes/default-systemuimode-edge-to-edge [24] developer.android.com/develop/ui/views/layout/edge-to-edge [25] docs.flutter.dev/ui/adaptive-responsive/safearea-mediaquery + leancode.co/blog/mastering-edge-to-edge-in-flutter.

---

## 3. Экраны (ранг = порядок сборки) и навигационный скелет

1. **UnlockGate** (мастер-пароль → Argon2id, прогресс реальной операции; recovery-kit ввод) — SPEC §2.3, без него нет данных.
2. **NoteListScreen** (главный): AppBar[⋮ сортировка/поиск] + SearchBar + sticky «Закреплённые» + слайдабл-список + contextual-бар multi-select + FAB «новая заметка» (`Icons.edit_note`, standard FAB, скругление 16dp; на mobile только, desktop — Ctrl+N) + индикатор синхронизации (маленький текст/чип в подвале AppBar: «✓ · 3 в очереди» — не toast, SPEC §2.2 / PWA-бриф §7.4).
3. **EditorScreen**: тулбар+редактор+статус автосейва (позиция стабильна — PWA-бриф §2.3); bottom-иерархия: AppBar(назад, ⋮: история/публикация/экспорт-заметки) → строка меты (папка/теги чипы — тап = bottom sheet).
4. **SearchScreen** (`SearchAnchor`, FTS5, подсветка snippet, чипы фильтров `FilterChip` 32dp).
5. **FoldersScreen / TagsScreen** — secondary-панели: на телефоне это **не отдельные destinations bottom-bar**, а drawer-«Папки» (`NavigationDrawer` — M3 для 3–5 верхних направлений + Our app header; но у нас дерево → свой sheet/экран) — **FROZEN**: вход в папки = кнопка «папка» в AppBar списка → полноэкранный `FolderPickerScreen` (дерево со счётчиками, «Все заметки/Без папки/Корзина» сверху) либо long-press наAppBar-иконку = быстрый выбор; отдельного «Экрана тегов» нет — таг-фильтр чипами + bottom sheet «Все теги» со счётчиками. Обоснование: у Simplenote/Joplin на телефоне теги/папки — слой над списком, а не peer-секции; bottom-навигация заметочному приложению не нужна (один список) — не изобретать destinations ради destinations [14][15].
6. **TrashScreen** = NoteList с `filter=deleted` (кнопки «Восстановить/Удалить навсегда» в contextual-баре) — переиспользование того же экрана, 0 нового UI.
7. **HistoryScreen** (ревизии: список-таймлайн, diff-view, откат) — из EditorScreen ⋮.
8. **SettingsScreen**: тема 4-pos, accent-palette, «dynamic color как в системе», font size/line length редактора (SPEC §2.1), плотность списка, устройства/выход, recovery kit.
9. **ConflictScreen** (side-by-side word-diff; из PWA-брифа §7.3; на мобильном — vertical split с прокруткой, не горизонтальный).

**Навигация — FROZEN: `go_router`** (не сырой Navigator 2.0 — сам Router это boilerplate без deep links; не Navigator 1.0 — нужны deep links `pn://<id>` (SPEC §2.1!), state restoration бэка-стека после kill процесса, URL-шеринг publish):
```
GoRouter(routes: [
  GoRoute('/unlock'),                       // redirect-гейт по unlocked+auth
  StatefulShellRoute → не нужен (один стек)
  GoRoute('/list',          // NoteListScreen (initial)
    routes: [GoRoute('search'), GoRoute('folder-picker'), GoRoute('tags')]),
  GoRoute('/note/:id'),     // EditorScreen, push (deep link pn:// → go('/note/$id'))
  GoRoute('/trash'),
  GoRoute('/note/:id/history'),
  GoRoute('/settings'),
  GoRoute('/conflict/:id'),
], restorationScopeId: 'pn')
```
`RestorationScope(id:)` + `GoRouter.restorationScopeId` + `ScrollController`/`ListView.restorationId` на списке → список восстанавливает скролл после kill/restore (см. §5). Deep link: `pn://<id>` из внешнего приложения/уведомления + `https://jin.mytolm.ru/n/<id>` не нужен (внутренний линк). Внутренние `pn://`-линки в тексте заметки ловит `Linkify`-тап-обработчик редактора → `context.go('/note/<id>')` с push-стеком «назад» (история переходов = Navigator stack, ограничение 30, дальше — заменять низ стека).

Ссылки §3: verygood.ventures/blog/routing-best-practices-in-flutter [26] docs.flutter.dev/ui/navigation [27] blog.redlinesoft.net/posts/flutter-navigation-2-api (state restoration аргумент) [28] m3.material.io/components/navigation-drawer [29].

---

## 4. Touch targets, шрифт, хаптика

1. **48×48dp** минимум на интерактив, ≥8dp между целями (M3/Android accessibility; `IconButton` M3 уже 48dp hit при 24dp иконке; чекбокс чек-листа в редакторе: визуал 20dp, hit-зона 48dp через `GestureDetector` + `behavior: opaque` с padding) [30][31]. В виджет-тестах: `SemanticsGuideline`-ассерты `androidTapTargetGuideline`, `labeledTapTargetGuideline`, `textContrastGuideline` + `tester.ensureSemantics()` [32].
2. **textScaler** (не `textScaleFactor` — deprecated): Android 14+ нелинейный скейл тестировать при 200% (`tester.platformDispatcher.textScaleFactorTestValue = 2.0`); лэйауты строк — `minHeight` не фикс-высота (§2.1); иконки не скейлятся — наш `AppIcon` масштабирует от `MediaQuery.textScaler` опционально; caps `TextScaler.withClamp(0.8, 2.0)` только для meta-строк где кламп спасает вёрстку, не для контура [33][32]. `RichText`/`Text.rich` скейлится через `Text`-обёртку автоматически — не строить `RichText` вручную без `textScaler.scale()`.
3. **Хаптика** (Android: Vibrator; паттерн — подтверждение действия, не украшение) [34][35]:
   - long-press вход в выделение: `HapticFeedback.mediumImpact()` (как выбор в системных списках);
   - toggle выделенной строки / pin / чекбокс чек-листа: `HapticFeedback.selectionClick()`;
   - dismiss свайпом в корзину: `HapticFeedback.mediumImpact()`;
   - destructive «Очистить корзину» подтверждён: `HapticFeedback.heavyImpact()`;
   - запрещена: хаптика при скролле/печати/появлении SnackBar (шум); уважать системный «touch feedback off» — `HapticFeedback` сам нет-оперирует только если устройство выключило вибрацию, в настройках приложения тумблер «Виброотклик».

Ссылки §4: [30] m3.material.io/foundations/designing/structure (48dp) [31] support.google.com/accessibility/android/answer/7101858 [32] verygood.ventures/blog/exploring-accessibility-and-digital-inclusion-with-flutter [33] docs.flutter.dev/release/breaking-changes/android-14-nonlinear-text-scaling-migration + api.flutter.dev isSystemTextScaler [34] dev.to/theplebdev a-quick-read-on-android-haptic-feedback-design-principles [35] api.flutter.dev HapticFeedback.

---

## 5. Splash, иконка, состояние

1. **Splash**: Android 12+ (API 31) System Splash Screen обязательный единственный легальный splash: настраивается через `@SplashScreen`-тему (`windowSplashScreenAnimatedIcon` = adaptive icon foreground 288dp в безопасной окружности 66dp, `windowSplashScreenBackground` = canvas темы) + `flutter_native_splash` для pre-31 [36][37]. В `MainActivity.onCreate`: `setOnExitAnimationListener { it.remove() }` + `WindowCompat.setDecorFitsSystemWindows(window,false)` — гасит двойное мерцание fade перед первым кадром Flutter [38]. Никаких брендинг-секондов в Dart-слое: первый Dart-кадр = UnlockGate/скелетон списка.
2. **Adaptive icon**: foreground/background слои (108dp, безопасные 66dp; маска circle/squircle/rounded square — проверять в маске circle: глиф «P»/карандаш не должен срезаться); monochrome-слой обязателен (Material You themed icons в лончере) [36]. Иконка = тот же glyph, что splash-аниматed icon.
3. **State restoration / «вернулся — продолжил»**:
   - `runApp` c `rootRestorationScope` + `MaterialApp(restorationScopeId: 'pn')`; каждый GoRoute-экран наследует scope; `ListView.builder(restorationId: 'noteList/<folderId>')` — позиция скролла выживает process death (API 35 low-end убивает часто) [39].
   - back-стек восстанавливается go_router restoration; выбранный фильтр/сортировка — в черновике restoration (`ValueRestorationMixin` или вручную `StringListCodec`), редактируемый текст заметки не нужен (черновик в SQLite-per-note мгновенно, SPEC autosave).
   - Возврат из редактора в список: список НЕ пересоздаётся (go_router сохраняет route state) + `PageStorageKey<String>('list')` страховкой; скролл к изменённой заметке не форсим — Joplin/Simplenote не форсят, пользователь сам найдёт, «прыжок» раздражает сильнее.
   - Lifecycle: `AppLifecycleState.paused` → flush outbox в SQLite (не сеть — battery-friendly, SPEC §2.2 WorkManager-fallback сам опросит).

Ссылки §5: [36] developer.android.com/develop/ui/views/launch/splash-screen [37] pub.dev/packages/flutter_native_splash (+issue#626 — известная яма Android 12+ fullscreen/icon_background: не ставить image, только icon из темы) [38] docs.flutter.dev/platform-integration/android/splash-screen [39] api.flutter.dev ListView (restorationId, PageStorage, scrollCacheExtent) + flutter/scroll_position.dart saveOffset.

---

## 6. Чего НЕ делать на low-end Android (источники jank в списках)

Правило: замеры только `flutter run --profile` + DevTools Performance overlay на реальном низком железе (6-летний Redmi-класс); UI-тред >16ms = jank [40][41].

1. **`Opacity`/`AnimatedOpacity` поверх больших областей** — вызывает `saveLayer()` (offscreen buffer, render target switch — на мобильных GPU катастрофа) [40]. Вместо: полупрозрачные цвета в `withValues(alpha:)` в `BoxDecoration`/`TextStyle`; fade изображений через `FadeInImage` (фрагментный шейдер, без saveLayer); никогда `Opacity` как корень строки списка.
2. **`BackdropFilter`/blur** — тот же saveLayer + большой fragment cost. В UI заметок blur не нужен вообще (в floating-стилях Instagram-пилов — не наша тема); glass-эффекты запретить [40].
3. **Clipping**: `ClipRRect` на каждой строке списка допустим, `Clip.antiAliasWithSaveLayer` — запрещён; скруглять контейнером с `BorderRadius` в decoration где можно [40].
4. **Огромные изображения/иконки**: у нас картинок нет (SPEC §0 вложений нет) — единственные растровые — иконки ≤48dp логических из asset-атласа; не тащить PNG 1024px «для качества» [41].
5. **Rebuild-штормы**: `setState` на весь экран при каждом keystroke редактора (гасится: автосейв дебаунс 750ms + редактирование изолировано в `EditorScreen`, список — другой route и не rebuild'ится); `StreamBuilder` на sync-события, вешанный выше списка, перестраивает список на каждый SSE-пинг → подписывать на уровень ячейки через `ValueListenable` per-row или селектор state-менеджера (Riverpod `select`/BLoC `buildWhen`) — заморозить один паттерн: **Riverpod, подписки через `.select()`**; `Consumer` минимального размера [42].
6. **Не кэшировать «на всякий случай» десятки тысяч виджетов**: `itemExtent`/`prototypeItem` задавать нельзя (строки переменной высоты из-за preview-строк) → вместо этого `prototypeItem` для компактного режима (ровно 40dp) где extent известен — бесплатная победа прокрутки [39]. `scrollCacheExtent` дефолт; не задирать.
7. **Тени и elevation** на каждой строке (карточки) — raster-дорого и визуально неверно (1px `Divider` — PWA-бриф §1).
8. **Анимации layout-свойств** (width/height/padding) — reflow каждый кадр; только transform/opacity-композитные (`AnimatedSize` в списке запрещён; анимация выделения — цвет+scale 0.98 через `AnimatedScale` кратковременно).
9. **Shimmer-скелетоны** на загрузке — ≤1.5s и один `RepaintBoundary` вокруг скелетона (иначе перерисовка всего списка каждый кадр) [41].
10. `const` конструкторы везде + `ListView.builder` (не `ListView(children:)`) + `RepaintBoundary` вокруг области списка при анимациях вне него — стандартный чеклист flutter.dev/perf [40][41].

Ссылки §6: [40] docs.flutter.dev/perf/best-practices [41] docs.flutter.dev/perf/ui-performance [42] docs.flutter.dev/perf/rendering-performance + riverpod.dev (select).

---

## 7. Итоговые замороженные решения

**ThemeSeed**: `const Color(0xFF2F6FED)` (= --accent PWA-брифа, один seed на app; `ColorScheme.fromSeed` light+dark; dynamic override Android 12+ при «Как в системе»; AMOLED = dark + surface-роли из таблицы §1.4). `Typography` без изменений (Roboto на Android через `Typography.material2021(platform:)`); редактор — `fontFamily: 'Lora'` (serif) + `JetBrains Mono`, размер из настроек (SPEC §2.1), скейлится textScaler'ом наравне с UI.

**dp/sp таблица (Android):**

| Токен | Значение | Где |
|---|---|---|
| gutter | 16dp | горизонтальные отступы compact |
| строка списка | 68dp min (3-стр.), 40dp (ком.) | NoteList |
| sticky header секции | 32dp | «Закреплённые» |
| AppBar | стандарт M3 64dp (medium 112? — нет, дефолт) | все |
| SearchBar | 56dp | шапка списка |
| touch target | 48×48dp, зазор 8dp | всё |
| icon / icon-button | 24dp / 48dp hit | всё |
| FAB | standard 56dp, radius 16dp | список |
| chip (фильтр) | 32dp, radius pill | теги-фильтры |
| checkbox чек-листа | 20dp визуал / 48dp hit | редактор |
| bottom sheet radius | 28dp top | выбор папки/тегов |
| редактор текст | 16sp, lh 1.55, max 72ch (desktop-width) | Editor |
| заголовок строки / превью / мета | 15sp w600 / 13sp / 12sp | NoteList |
| toolbar редактора | высота 48dp, над IME | Editor |
| snack bar | floating, radius 4dp, 5s | undo |
| motion | 150–250ms, M3 emphasized easing; off при `disableAnimations` MediaQuery | всё |

**Widget-to-screen map (кодеру):**

| Экран | Скелет |
|---|---|
| UnlockGate | `Scaffold` + `TextField(obscure, TextInputAction.done)` + `LinearProgressIndicator(indeterminate)`Argon2-isolate |
| NoteListScreen | `Scaffold(appBar, body: CustomScrollView[ SliverPersistentHeader(pinned), SliverList(Slidable+InkWell)] , floatingActionButton: FAB, endDrawer?)`, contextual: swap `AppBar` виджета по `selection.notEmpty`, `flutter_slidable` + `SlidableAutoCloseBehavior`, `SnackBar` undo, `SearchAnchor` |
| EditorScreen | `PopScope(canPop:false async-save)` + `Scaffold(resizeToAvoidBottomInset:true, body: Column[ MetaChipsRow(WidgetAction.chips), Expanded(ScrollView(Editor markdown)) ])`, тулбар `AnimatedPadding(bottom: viewInsets.bottom)` |
| FolderPicker/Tag sheet | `showModalBottomSheet(showDragHandle, useSafeArea)` + `ListView` дерево indent16 / `Wrap(FilterChip)` |
| SearchScreen | `SearchAnchor` full-screen + `ListView` результатов + `mark`-подсветка `Text.rich` |
| Trash/History/Settings/Conflict | переиспользование NoteList / `TimelineTile`-список / `ListView(ListTile+SwitchListTile)` / вертикальный diff `Row(Expanded SelectableText×2)` |
| App root | `MaterialApp.router(goRouter с restorationScopeId)`, `ThemeData(useMaterial3:true)` ×3 режима, `DynamicColorBuilder` |

**Definition of done для M2-Android**: edge-to-edge корректен на API 35 устройстве/эмуляторе (инсеты статуса+нав), predictive-back анимируется, long-press selection работает, 200% шрифта без обрезаний на 360dp, список 5k заметок держит 60fps в profile-mode на низком железе (Performance overlay без красных), restoration скролла после `adb shell am kill`.
