# PersonalNotes PWA — дизайн-бриф UI (best practices 2025–2026)

Дата: 2026-11-28. Источник: веб-исследование Simplenote, Standard Notes, Joplin, Bear, Obsidian, Notion, UpNote, Memos + паттерн-библиотеки (MDN, WAI-ARIA APG, GitLab Pajamas, Material 3). Ссылки в конце каждого раздела. Привязка к SPEC: §2.1 (notes UI), §2.3 (E2EE/'untitled'/клиентский FTS), §4 (TS+Vite, CodeMirror 6, wa-sqlite).

Общие принципы (заморозить): desktop-first, плотный список, один акцентный цвет, без карточных теней между панелями (1px разделители), serif/sans-разделение «интерфейс vs проза», движение 120–300ms ease-out, `prefers-reduced-motion` = мгновенно.

---

## 1. Раскладка: три панели против двух

**Решение: три панели по умолчанию, desktop-first.** Консенсус всех заметочных приложений (Bear, UpNote, Joplin, Apple Notes, Simplenote web) — трёхколоночная master-detail для заметок+навигации; Obsidian с его вкладками — исключение и регулярно критикуется за это [5].

1. **CSS Grid с фиксированными треками**: `grid-template-columns: var(--w-nav) var(--w-list) minmax(0,1fr)` — `--w-nav: 240px`, `--w-list: 320px`, редактор гибкий с ограничением ширины текста `max-width: 72ch` (reading measure ~65–75ch). Панели закреплены в `grid-column` 1/2/3, чтобы при схлопывании сосед не прыгал; схлопнутая панель → `inert` (не ловит Tab) [4][1]. Переключатели: «скрыть папки» (→2 панели) и «режим фокуса» (→только редактор), оба с `aria-pressed` и сменой label.
2. **Плотность строки списка**: высота 64–72px, отступы 12/16px; три строки: заголовок (600, 14px) → превью 1–2 строки (13px, muted, line-clamp) → мета (дата + теги, 12px, muted). Это канонический «редакторский» паттерн Apple Notes/Bear; компактный режим (1 строка, 36px) — тумблер плотности, как рекомендует Novlr (строки вместо карточек ≈ ×3 заметок на экран) [1][3]. Селект: фон `--surface-raised` + левая акцентная полоса 3px в цвет тега/папки (Bear) [2].
3. **Счётчики**: в дереве папок — справа muted-число (как Apple Notes/Joplin); в дереве тегов — то же. Pinned — отдельная секция сверху со sticky-заголовком, не отдельный экран.
4. **Виртуализация списка обязательна** с расчёта на 200k заметок (SPEC §3): TanStack Virtual (~7k звёзд, headless, TS) или эквивалент для выбранного фреймворка; буфер overscan 5 строк [8].

Ссылки: [1] roadmap.novlr.org/features/posts/improve-notes-ux · [2] github.com/Meliwat/awesome-ios-design-md …/bear/DESIGN.md · [3] …/apple-notes/DESIGN.md · [4] designlounge.live/p/tablet-notes-three-pane.md · [5] reddit.com/r/ObsidianMD …singlepane · [8] bestofjs.org projects?tags=virtual-list

## 2. Markdown-редактор: CodeMirror 6 live-preview

**Решение: live-preview в одном редакторе (Obsidian-стиль), split-preview — второй режим, не дефолт.** Живой предпросмотр = «декорация, никогда трансформация»: markdown остаётся source of truth, рендер — view-only decorations, copy/save байт-идентичны исходнику [1][3].

1. **Стек**: `@codemirror/lang-markdown` + `@lezer/markdown` (1.6.x) — база; live-preview layer: `codemirror-live-markdown` (0.5.x alpha, Obsidian-style, модульный) или `@atomic-editor/editor`; оба peer-зависят от CM6. Оба молоды (alpha/small) — держать абстракцию «preview extension» над CM6, чтобы менять плагин не трогая app. Fallback: свой минимальный ViewPlugin (скрывать маркеры вне активной строки — паттерн обсуждается и воспроизводим за ~300 строк) [2][3][4].
2. **Split preview (тумблер, Ctrl+E)**: второйpane с рендером remark/markdown-it + синхронный скролл по якорям заголовков. Не дефолт: Bear прямо запрещает отдельный preview-экран, Obsidian live-preview победил. Для publish-превью переиспользовать тот же рендерер, что и `/p/<slug>/`-рендер на сервере нельзя (сервер слеп до publish) — клиентский preview = эталон снимка.
3. **Autosave/dirty-state**: дебаунс 750–1000ms после последнего нажатия → статус-строка в шапке редактора текстом, не спиннером: `Не сохранено → Сохраняем… → Сохранено (локально) · только после sync-акcepта: «Синхронизировано»` (GitLab Pajamas: inline-индикатор рядом с контентом, не toast; saasui: «Saved» должно означать server truth — при E2EE это критично: локальный outbox ≠ saved). Индикатор в стабильной позиции (правый верх редактора), никогда не исчезает без состояния финала [5][6].
4. Чекбоксы `- [ ]`: клик поDecoration-виджету 18px (хит-зона 44px) переключает текст исходника; vim-режим — только через `@replit/codemirror-vim` (v1.x) как opt-in настройка, не в v1 скоупе UI.

Ссылки: [1] github.com/frostyard/frostnotes …adr/0007-edit-in-codemirror-6-with-live-preview.md · [2] discuss.codemirror.net …hybrid-markdown-editing 9660 · [3] github.com/kenforthewin/atomic-editor · [4] github.com/blueberrycongee/codemirror-live-markdown (npm 0.5.1-alpha) · [5] design.gitlab.com/patterns/saving-and-feedback · [6] saasui.design/blog/saas-autosave-save-states-ux-patterns · доп.: esli.blog/posts/standardnotes-milkdown (Milkdown Crepe 7 — если когда-нибудь понадобится WYSIWYG, но это ProseMirror-путь, не CM6)

## 3. Мгновенный поиск (клиентский FTS)

1. **Дебаунс 120–150ms** для локального FTS5 (это не сеть — longer debounce = ощущение тормозов; Smashing/Denny Pratama: никогда не фризить UI, всегда async, результат над фильтрами) [1][2]. wa-sqlite в IDB/OPFS даёт <10ms на 200k заметок при BM25 — показывать count+время («142 заметки · 8ms») — доверие к «мгновенности».
2. **Подсветка**: `<mark>` в превью списка (FTS5 `snippet()`/`highlight()` — бесплатно gives контекст ±10 слов) + `@codemirror/search` (built-in `highlightSelectionMatches`) для подсветки в редакторе, `Ctrl+F` внутри заметки. Навигация Enter/↓↑ по результатам; Esc очищает поле, не закрывая панель (паттерн VS Code).
3. **Синтаксис поля**: `tag:работа папка:идеи #tag !pinned` — префикс-токены в строке поиска parsing → чипы (см. §4); обычный текст → FTS5 MATCH с bm25-ранжированием, заголовок вес ×3 (первая строка зашифрована → ранжируем поsnippet тела + кэшу заголовков).
4. Активные фильтры = **removable chips над списком** (Material 3 filter chips: height 32px, radius pill, × справа, «Сбросить всё» в конце) [3]; состояние поиска/filters в URL hash — шеринг и возврат после перезагрузки [2].

Ссылки: [1] smashingmagazine.com/2021/07/frustrating-design-patterns-broken-frozen-filters · [2] dennypratama.com/blog/search-filter-ux-perceived-performance-state-chaos-post-mortem · [3] m3.material.io/components/chips/guidelines

## 4. Навигация теги+папки

1. **Одно левое дерево, две секции**: «Папки» (дерево, 1 заметка = 1 папка + «Без папки» + «В корзине»/«Закреплённые» smart-entries сверху — как Bear smart-filters: Untagged/Todo/Today/Archive/Trash) и «Теги» (плоский список с ручным порядком `index` из SPEC + счётчики). Не два сайдбара (жалоба на Joplin: теги едут за деревом папок — отдельная фиксированная секция с разделителем [1]).
2. **Treeview = WAI-ARIA APG**: `role=tree/treeitem/group`, `aria-expanded`+`aria-controls` на группах, `aria-current` на выбранной, chevron поворот 90°/150ms, collapsed-узлы `visibility:hidden`+не в tab-order, indent вложенности 16–18px [2][3]. Клавиши: ↑↓ фокус, →раскрыть/←свернуть/Enter выбрать.
3. **Drag-n-drop заметок в папки и reorder тегов**: HTML5 DnD + видимый drop-indicator (линия 2px accent). Обязателен клавиатурный эквивалент: Space=grab → ↑↓/→ выбор папки → Enter=drop, Esc=cancel, анонс в `aria-live=polite` («Перемещено в „Идеи“») — WCAG 2.1.1; `aria-grabbed/aria-dropeffect` не использовать (deprecated) [4][5]. Альтернатива в контекстном меню: «Переместить в папку…».
4. **Комбинации фильтров папка×теги**: папка — radio-выбор в дереве (single), теги — AND-чипы (мультивыбор как Simplenote «фильтр по нескольким тегам» [6]); активная комбинация показывается чипами (см. §3.4). Клик по inline `#тегу` внутри текста заметки (Bear/UpNote-стиль: токен accent-цвета) добавляет фильтр.

Ссылки: [1] discourse.joplinapp.org t/7886 · [2] w3.org/WAI/ARIA/apg/patterns/treeview · [3] designlounge.live/p/tablet-notes-three-pane.md · [4] react-aria.adobe.com/blog/drag-and-drop · [5] WCAG 2.1.1 (w3.org/WAI/WCAG21/Understanding/keyboard) · [6] simplenote.com/help

## 5. Темы light/dark/AMOLED: токены

1. **Двухслойные токены**: primitive (`--gray-900: #1976d2`…) → semantic (`--surface`, `--surface-raised`, `--text-primary`, `--text-muted`, `--accent`, `--border`, `--danger`) — компоненты знают только semantic. Тема = смена семантических значений на `:root[data-theme=dark|amoled]`; переключатель Auto→Light→Dark→AMOLED; `Auto` = `@media (prefers-color-scheme: dark)` + слушать `change`-событие matchMedia; обязательно `color-scheme: light|dark` на корне (нативные скроллбары/формы) [1].
2. **AMOLED = dark с точечной заменой канваса на `#000`**: surface-уровни поднимаются не тенями, а светлотой (dark elevation = светлее фон: #000 → #0d0d0f → #17171a); текст в dark/amoled не `#fff` — #E6E6E9/#DEDEE1 (HAL); borders 1px `--border` вместо теней между панелями [2][3]. OLED-выгорание: крупные статичные элементы не чисто-белые; battery-savings-аргумент AMOLED преувеличен [4] — позиционировать как комфорт глаз.
3. **Accent color**: один `--accent` (дефолт — синий/индиго), пользовательский override одной CSS-переменной из палитры 6–8 готовых; контраст accent-на-поверхности ≥4.5:1 для текста на чипе, иначе текст `--on-accent` авто-тёмный/светлый. Accent только на: selection, active-строка (левая полоса), focus-ring, чекбоксы, primary-кнопка, inline-теги. Остальное — grayscale [Bear: «one accent»].
4. Focus-visible ring: `outline: 2px solid var(--accent); outline-offset: 2px`, видим на light и dark поверхностях [3].

Ссылки: [1] MDN color-scheme / developer.mozilla.org …prefers-color-scheme · [2] github.com/ente/ente discussions/10976 (true-black паттерны) · [3] designlounge…reduced motion/focus rings · [4] xda-developers.com/amoled-black-vs-gray-dark-mode

## 6. Keyboard-first UX

Методика: единый keymap-реестр (строка → команда → when-условие: list/editor/global), рендерить hotkey в command palette напротив команды (Obsidian-совет: палитра учит хоткеям) [1].

1. **Command palette: `Ctrl+K`** (fuzzy-поиск всех команд; Notion использует Ctrl+K/Ctrl+P для быстрого перехода, VS Code — Ctrl+Shift+P; для notes-приложения занимаем Ctrl+K под команды, как Obsidian Cmd+P). Библиотеки: own-over CM6-_autocomplete или `cmdk` (если React)/`terminal-kit`-аналог; fuzzy: `fuse.js` 7.x. Плюс **quick switcher `Ctrl+O`** — fuzzy по заголовкам из локального кэша (Obsidian muscle memory) [1].
2. Карта (Windows-first, Ctrl=Cmd): `Ctrl+N` новая заметка · `Ctrl+K/Ctrl+Shift+P` палитра · `Ctrl+O` quick switcher · `Ctrl+F` глобальный поиск (фокус в поле поиска) · `Ctrl+E` toggle preview/split · `Ctrl+S` форс-save (noop-ощущение «надёжности», browser-suppress) · `Ctrl+Shift+D` тема · `Ctrl+B/I` bold/italic · `Ctrl+Shift+T` checkbox toggle · `Tab/Shift+Tab` отступ/indent · `Alt+←/→` история навигации · `Esc` закрыть палитру/выход из фильтра · `Ctrl+.` переключение фокуса панель навигации→список→редактор (три панелей цикл — заимствование из mutator-паттернов Obsidian-сообщества) · vim layer: `@replit/codemirror-vim` opt-in.
3. В списке заметок стрелки ↑↓ перемещают выбор без кликов (Novlr: «browsing needs no clicks») [4]; Enter — в редактор, Esc — обратно в список (desktop); `Delete` → soft-delete в Trash с undo-toast 5s (`Ctrl+Z` отменит).
4. Never-bind: `Ctrl+W/T/L/R` (браузер), одиночная `Escape` внутри редактора без открытого overlay.

Ссылки: [1] forum.obsidian.md/t/obsidian-hotkeys-favorites-and-best-practices/12125 · notion.com/help/keyboard-shortcuts · github.com/Faheddor? cmdk (npm `cmdk` 1.x) · [4] roadmap.novlr.org/features/posts/improve-notes-ux

## 7. E2EE-специфичный UX

1. **«Untitled» — нормально и честно**: до дешифровки заголовок = `Без названия` (italic muted, как Standard Notes/SPEC §7), теги не показываем вовсе (они в шифротексте), поиск по такой заметке не работает — показываем это в статусе первого запуска, а не молчим. После первой расшифровки сессии заголовки кэшируются в локальной БД (индекс FTS строится из plaintext-кэша — SPEC §2.3 так и задумал).
2. **Разблокировка ключа = полный экран-гейт после логина**: один пароль → Argon2id (busy 1–3s, спиннер с текстом «Расшифровываем ключ…», прогресс реальной операции, не декорация), затем список заполняется пачками по ~200 заметок (скелетоны строк — серые полосы title/preview, shimmer ≤1.5s; skeleton лучше спиннера для списков [2]), порядок: pinned→recent. Параллельно: pull sync идёт сразу (метаданные открыты).
3. **Sync/конфликты (Standard Notes-модель)** [3][4]: текущая редактируемая заметка при конфликте НЕ меняется на глазах (SN правило: «keep the current note as it is, so text doesn't shift while you're editing»); неразрешимое слово-диффом → создаётся **конфликтная копия-заметка** `Заголовок (конфликт 2026-11-28)` с pinned-баннером в обеих копиях: «Обнаружено расхождение после синхронизации. Сравнить | Оставить обе | Это лишнее» → «Сравнить» открывает side-by-side word-diff view (green/red inline), кнопки «Взять левое / правое / объединить» в редактор. Счётчик конфликтов — бейдж в статус-баре, никогда не toast-and-forget.
4. **Статус-бар синхронизации** (низ левого дерева): `Синхронизировано ✓ · 3 в очереди · offline-иконка` — SSE-статус видим (GitLab: persistent inline, не toast); failed decrypt одной заметки (bit-rot/смена ключа) → lock-иконка 🔒 в строке списка + в редакторе кнопка «Разблокировать этой заметке паролем» (per-note DEK rewrap) — не блокировать всё приложение.

Ссылки: [2] javascript.plainenglish.io/what-are-effective-skeleton-screens · skeleton-паттерны dev.to/sanderdebr · [3] standardnotes.com/blog/microupdate-server-status-and-conflicts · [4] github.com/standardnotes/forum/issues/1569

## 8. Responsive-коллапс трёх панелей

1. **Брейкпоинты по ширине контейнера (ResizeObserver), не окна** — корректно в split-view/PWA-окнах [1]: `≥1280px` — 3 панели (240/320/flex) · `1024–1279` — 3 панели с collapsible навигацией (икон-рейл 56px по `Ctrl+B`, hover-expand) · `768–1023` — 2 панели (список+редактор, навигация overlay-drawer 280px) · `<768` — постранично.
2. **Мобильный стек = pushed navigation** (Apple/Bear: sidebar→list→editor как отдельные экраны с back-кнопкой, swipe-back) [Bear-design], а не все три в одном скролле. Состояние какой-панели- каскад — в URL (`/#/folder/<id>/note/<id>`) чтобы back/forward работали.
3. Скрытые панели `inert` + `visibility:hidden` (не ловят Tab/Focus) [designlounge]; анимация — transform slide, никогда `width`-анимация (рефлоу текста на каждом кадре — главный anti-pattern) [designlounge].
4. Мобильные цели ≥44px (Material) / 48px, bottom sheet вместо dropdown-меню, long-press = контекстное меню заметки, FAB «новая заметка» только на <768px (на десктопе — кнопка в шапке списка + Ctrl+N).

Ссылки: [1] webberui.com/en/docs/tri-pane-workspace-shell · MDN Common_grid_layouts · designlounge.live/p/tablet-notes-three-pane.md

---

## Design tokens — стартовый CSS-набор

```css
:root {
  /* spacing: 4px base */
  --sp-1: 4px;  --sp-2: 8px;  --sp-3: 12px; --sp-4: 16px;
  --sp-6: 24px; --sp-8: 32px; --sp-12: 48px; --sp-16: 64px;
  /* layout */
  --w-nav: 240px; --w-list: 320px; --w-editor-measure: 72ch;
  --row-h: 68px; --row-h-compact: 36px; --tree-row-h: 32px; --chip-h: 24px;
  /* type scale (rem, 14px UI base) */
  --font-ui: "Inter", system-ui, sans-serif;
  --font-editor: "Lora", Georgia, serif;      /* + mono-opt: "JetBrains Mono" */
  --font-mono: "JetBrains Mono", ui-monospace, monospace;
  --fs-xs: 0.75rem; --fs-sm: 0.8125rem; --fs-base: 0.875rem;
  --fs-md: 1rem; --fs-lg: 1.125rem; --fs-xl: 1.25rem; --fs-2xl: 1.5rem;
  --lh-ui: 1.4; --lh-editor: 1.55;            /* Bear-style breathing */
  /* radii */
  --r-sm: 5px; --r-md: 8px; --r-lg: 12px; --r-pill: 999px;
  /* shadow — только overlay/FAB, никогда между панелями */
  --shadow-1: 0 1px 3px rgb(0 0 0 / .12);
  --shadow-2: 0 4px 16px rgb(0 0 0 / .18);
  /* motion */
  --dur-fast: 120ms; --dur-base: 200ms; --ease: cubic-bezier(.2,0,0,1);
  @media (prefers-reduced-motion: reduce) { --dur-fast: 0ms; --dur-base: 0ms; }
}

/* semantic — light */
:root, [data-theme="light"] { color-scheme: light;
  --canvas:#f7f7f5; --surface:#ffffff; --surface-raised:#ffffff;
  --surface-sunken:#efefec; --selection:#d7e5fb;
  --text-primary:#1c1c1e; --text-secondary:#5c5c63; --text-muted:#8e8e93;
  --border:#e2e2df; --border-strong:#c9c9c5;
  --accent:#2f6fed; --on-accent:#ffffff; --danger:#d64545; --warn:#b7791f; --ok:#2e7d4f;
}
/* dark */
[data-theme="dark"] { color-scheme: dark;
  --canvas:#17171a; --surface:#1e1e22; --surface-raised:#26262b;
  --surface-sunken:#121215; --selection:#2b4a7a;
  --text-primary:#e6e6e9; --text-secondary:#a3a3ab; --text-muted:#71717a;
  --border:#2e2e34; --border-strong:#3d3d44;
  --accent:#5b8def; --on-accent:#0d0d0f; --danger:#e06c6c; --warn:#d0a24f; --ok:#5cb87f;
}
/* AMOLED: dark + pure-black canvas; elevation = светлее, а не тень */
[data-theme="amoled"] { color-scheme: dark;
  --canvas:#000000; --surface:#0c0c0e; --surface-raised:#161619;
  --surface-sunken:#000000; --selection:#24406b;
  --text-primary:#dedee2; --text-secondary:#9d9da5; --text-muted:#6b6b73;
  --border:#212126; --border-strong:#303036;
  --accent:#5b8def; --on-accent:#000000; --danger:#e06c6c; --warn:#d0a24f; --ok:#5cb87f;
}
/* accent-override: 8 готовых значений в одну переменную */
```

## Инвентарь экранов/компонентов PWA (ранг = порядок сборки)

1. **App shell**: 3-pane grid + токены + тема-переключатель + routing hash — каркас всего.
2. **UnlockGate + keystore-UI**: разблокировка master key (Argon2 spinner, recovery-kit экран) — без него нет данных.
3. **NoteList**: виртуализированный список, 3-строчная строка, pinned-секция, скелетоны, «untitled»-placeholder, контекстное меню.
4. **FolderTree + TagList** (APG treeview, счётчики, DnD + клавиатурный drop).
5. **EditorPane**: CM6 + lang-markdown + live-preview ext, status-bar autosave (`Не сохранено/Сохраняем/Сохранено/Синхронизировано`), чекбоксы, font-size/line-length настройки (SPEC §2.1).
6. **SearchBar + FilterChips**: FTS5 wa-sqlite, подсветка snippet, `tag:`-парсер, URL-state.
7. **StatusBar sync**: SSE-статус, outbox-счётчик, offline-бейдж.
8. **ConflictView**: banner + side-by-side word-diff merge UI.
9. **CommandPalette** (Ctrl+K) + **QuickSwitcher** (Ctrl+O) + keymap-реестр.
10. **VersionHistory** (ревизии, preview diff, откат) и **TrashView**.
11. **Settings** (темы, редактор, sort-дефолты, устройства) + **Publish/Unpublish dialog** (с предупреждением «вы публично дешифруете заметку»).
12. **Mobile cascade** (<768 pushed-nav, drawer, FAB) — политьровать после desktop-MVP.
13. Published page template `/p/<slug>/` — минимальный рендер (без chrome, theme=light, reading measure 72ch).

---

### Источники (сводно)
- Three-pane/плотность: https://roadmap.novlr.org/features/posts/improve-notes-ux · https://designlounge.live/p/tablet-notes-three-pane.md · https://github.com/Meliwat/awesome-ios-design-md (bear/apple-notes DESIGN.md) · https://reddit.com/r/ObsidianMD/comments/1v6y0fc
- CM6 live-preview: https://github.com/frostyard/frostnotes/blob/main/docs/adr/0007-edit-in-codemirror-6-with-live-preview.md · https://discuss.codemirror.net/t/hybrid-markdown-editing-preview-for-unfocused-lines-raw-for-active-line/9660 · https://github.com/blueberrycongee/codemirror-live-markdown · https://github.com/kenforthewin/atomic-editor · https://www.npmjs.com/package/@lezer/markdown · https://esli.blog/posts/standardnotes-milkdown
- Autosave: https://design.gitlab.com/patterns/saving-and-feedback/ · https://www.saasui.design/blog/saas-autosave-save-states-ux-patterns · https://ui-patterns.com/patterns/autosave
- Поиск/фильтры: https://www.smashingmagazine.com/2021/07/frustrating-design-patterns-broken-frozen-filters/ · https://dennypratama.com/blog/search-filter-ux-perceived-performance-state-chaos-post-mortem · https://m3.material.io/components/chips/guidelines
- Дерево/DnD: https://www.w3.org/WAI/ARIA/apg/patterns/treeview · https://react-aria.adobe.com/blog/drag-and-drop · https://discourse.joplinapp.org/t/7886 · https://help.getupnote.com/organize-and-manage-notes/organize-with-tags
- Темы: MDN color-scheme/prefers-color-scheme · https://github.com/ente/ente/discussions/10976 · https://www.xda-developers.com/amoled-black-vs-gray-dark-mode/
- Клавиатура: https://forum.obsidian.md/t/obsidian-hotkeys-favorites-and-best-practices/12125 · https://www.notion.com/help/keyboard-shortcuts
- E2EE UX: https://standardnotes.com/blog/microupdate-server-status-and-conflicts · https://github.com/standardnotes/forum/issues/1569 · https://javascript.plainenglish.io/what-are-effective-skeleton-screens-56352f775c4e
- Responsive: https://webberui.com/en/docs/tri-pane-workspace-shell · https://developer.mozilla.org/en-US/docs/Web/CSS/Guides/Grid_layout/Common_grid_layouts
- Данные: https://simplenote.com/help/ · https://usememos.com/ · https://leofebey.com/blog/upnote-review · https://rxdb.info/articles/alternatives/turso-alternative.html (wa-sqlite контекст)
