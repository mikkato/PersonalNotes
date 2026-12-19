import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../crypto/biometric_unlock.dart';
import '../state/providers.dart';
import '../storage/local_storage.dart';
import '../util/applog.dart';
import 'pane_widths.dart';
import 'screens/editor_screen.dart';
import 'screens/folders_screen.dart';
import 'screens/notes_list.dart';
import 'screens/settings_screen.dart';
import 'screens/tags_screen.dart';
import 'screens/trash_screen.dart';
import 'screens/unlock_screen.dart';
import 'screens/about_screen.dart';
import 'widgets/status_bar.dart';

/// 3-pane shell (design §6): ≥600dp → NavigationRail + list + editor;
/// narrow (<600dp) → list with back-stack navigation to editor.
class ShellScreen extends ConsumerStatefulWidget {
  const ShellScreen({super.key});

  @override
  ConsumerState<ShellScreen> createState() => _ShellScreenState();
}

class _ShellScreenState extends ConsumerState<ShellScreen>
    with WidgetsBindingObserver {
  int _rail = 0; // 0 notes, 1 trash, 2 tags, 3 folders, 4 settings
  String? _selectedId;
  // v1.8.2: баннер «локальный режим» при запуске оболочки — 5 секунд
  bool _localBanner = false;
  Timer? _localBannerTimer;
  // v1.9.24: пользовательские ширины панелей (перетаскиваемые разделители),
  // сохраняются между запусками
  PaneWidths _paneW = const PaneWidths();

  /// v1.4 «как Bitwarden»: native-канал «был ли телефон заблокирован и
  /// разблокирован, пока мы стояли на паузе».
  static const _device = MethodChannel('pn/device');

  /// macOS-порт: периодический pull с Диска (см. initState).
  Timer? _macPullTimer;

  /// v1.8.2: мессенджер оболочки — баннер живёт в НЁМ, а не в корневом
  /// мессенджере MaterialApp: при уходе с экрана (UnlockScreen/выход из
  /// режима) вместе с ShellScreen исчезает и баннер (рой: висячий баннер
  /// с мёртвой кнопкой поверх экрана разблокировки).
  ScaffoldMessengerState? _shellMessenger;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // macOS-порт: «сделал на телефоне — появилось здесь». Пока оболочка
    // жива (значит MK в памяти и экран разблокирован), тянем Диск каждые
    // 3 мин; idle-ответ — один HEAD-запрос sha (ядро сверяет remoteBaseHash
    // и не дёргает файлы). Закрыто/заблокировано — остаётся фоновый таймер
    // main.dart (15 мин, MK из SecretStore) и syncNow на resume/unlock.
    // Тестовый хост исключён: в fake-async периодический Timer = «Timer is
    // still pending» (тот же пайпит, что у consumeUnlock/snack-гарда).
    if (Platform.isMacOS &&
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      _macPullTimer = Timer.periodic(const Duration(minutes: 3), (_) {
        if (ref.read(mkSessionProvider).mk != null) {
          ref.read(orchestratorProvider).syncNow();
        }
      });
    }
    // v1.9.24: восстановить пользовательские ширины панелей
    PaneWidths.load().then((w) {
      if (mounted) setState(() => _paneW = w);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      ref.read(notesProvider.notifier).refresh();
      ref.read(orchestratorProvider).syncNow();
      // v1.8.2 → disk revision: напоминание, что синхронизация с Диском
      // выключена, — 5 с при каждом запуске оболочки (после разблокировки)
      if (await ref.read(daoProvider).metaGet('local_only') == '1' &&
          mounted) {
        setState(() => _localBanner = true);
        _shellBannerMessenger()?.showMaterialBanner(MaterialBanner(
          key: const Key('local-mode-banner'),
          leading: Icon(Icons.phone_android_outlined,
              // рой: default iconTheme (black54) на подложке баннера =
              // 2.30:1 в светлой теме; токен вторичного текста — 5:1+
              color: Theme.of(context).colorScheme.onSurfaceVariant),
          content: const Text('Локальный режим: заметки только на этом '
              'устройстве'),
          actions: [
            TextButton(
                key: const Key('local-mode-banner-ok'),
                onPressed: _dismissLocalBanner,
                child: const Text('Понятно')),
          ],
        ));
        _localBannerTimer = Timer(const Duration(seconds: 5), () {
          if (mounted) _dismissLocalBanner();
        });
      }
    });
  }

  /// v1.8.2: баннер показываем только когда build уже отработал и
  /// мессенджер оболочки захвачен (первый post-frame — до первого build).
  ScaffoldMessengerState? _shellBannerMessenger() => _shellMessenger;

  /// v1.8.2: снятие баннера локального режима (таймер или «Понятно»).
  void _dismissLocalBanner() {
    _localBannerTimer?.cancel();
    _localBannerTimer = null;
    if (!_localBanner) return;
    if (mounted) setState(() => _localBanner = false);
    _shellMessenger?.hideCurrentMaterialBanner();
  }

  @override
  void dispose() {
    _localBannerTimer?.cancel();
    _macPullTimer?.cancel();
    // баннер живёт в _scoped-мессенджере ВНУТРИ нашего subtree — он
    // уничтожается вместе с ним (дочерние элементы разбираются раньше
    // dispose родителя, поэтому трогать его отсюда нельзя: controller уже
    // disposed). Самостоятельной очистки не требуется.
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // v1.4 «как Bitwarden» (решение на RESUME, не на паузе):
    //  • телефон блокировали и разблокировали (native видел USER_PRESENT /
    //    SCREEN_OFF) — системный кред уже доказан, пускаем сразу к заметкам;
    //  • приложение просто сворачивали — открываем гейт (auto-челлендж
    //    палец/PIN, пароль как запасной путь).
    // На паузе роняем MK из памяти сразу (в secure storage он живёт и для
    // WorkManager-пуша); решение о витрине — на resumed.
    if (state == AppLifecycleState.resumed) {
      unawaited(_onResumed());
      return;
    }
    if (state == AppLifecycleState.detached) return;
    // челлендж в момент паузы (подтверждение device-PIN вешает keyguard) —
    // не трогаем ничего, флоу разблокировки сам дойдёт до конца
    if (ref.read(biometricUnlockProvider).authInProgress) return;
    // v1.9.5: SAF-пикер папки открыт (чужая активность поверх нас = пауза).
    // Сброс MK выкидывал на UnlockScreen ДО записи экспорта — возвращение из
    // системного диалога не считается «приложение сворачивали».
    if (LocalStorage.pickerActive) return;
    // v1.7 CRITICAL: очередь observers — Shell раньше Editor, прямой lock
    // обнулял MK ДО _flushSynced редактора и правка (последние <2 с до
    // сворачивания) терялась молча. Микротask даёт синхронной части
    // _flushSynced+saveNote (чтение session.mk) отработать первыми.
    scheduleMicrotask(() {
      if (ref.read(biometricUnlockProvider).authInProgress) return;
      ref.read(mkSessionProvider).lockInMemory();
    });
  }

  Future<void> _onResumed() async {
    ref.read(orchestratorProvider).syncNow();
    final session = ref.read(mkSessionProvider);
    if (session.mk != null) return; // ещё не блокировались
    if (ref.read(biometricUnlockProvider).authInProgress) return;
    var deviceUnlocked = false;
    // native-канал живёт на Android и macOS-порте; тестовый хост исключён:
    // вызов в канал без обработчика там не бросает и не резолвится НИКОГДА
    // (тот же пайпит, что в orchestrator conn-gate), await повис бы вечо
    if ((Platform.isAndroid || Platform.isMacOS) &&
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        deviceUnlocked = await _device
            .invokeMethod<bool>('consumeUnlock')
            .timeout(const Duration(seconds: 2)) ?? false;
      } catch (_) {
        // канал недоступен/таймаут — считаем, что устройство не блокировали
      }
    }
    if (deviceUnlocked) {
      // ключ на место из secure storage — без повторного челленджа:
      // системный кред устройства уже пройден
      final ok = await session.restore();
      if (ok) {
        AppLog.i('lock', 'смартфон разблокирован — вход без палеца/PIN');
        return;
      }
    }
    // v1.9.6 «окно разблокировки» (3 мин после успешной разблокировки):
    // возврат в свёрнутое приложение в пределах окна — MK молча поднимается
    // из secure storage. Многозадачность (копировать/вставить) не должна
    // стоить повторной разблокировки на каждом чихе.
    final graceUntil = ref.read(unlockGraceUntilProvider);
    if (graceUntil != null && DateTime.now().isBefore(graceUntil)) {
      final ok = await session.restore();
      if (ok) {
        AppLog.i('lock',
            'возврат в окне разблокировки — вход без челленджа');
        return;
      }
    }
    AppLog.i('lock', 'возврат в свёрнутое приложение — нужен палец/PIN');
    ref.read(lockedProvider.notifier).state = true;
  }

  @override
  Widget build(BuildContext context) {
    // v1.2 ФИЧА 2: после первого разблокирования RootGate уже выбросил себя
    // из стека (pushAndRemoveUntil) — витрину закрываем отсюда, иначе на
    // locked=true не осталось бы слушателя.
    ref.listen<bool>(lockedProvider, (_, locked) {
      if (!locked || !mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Navigator.of(context).pushAndRemoveUntil(
            MaterialPageRoute(builder: (_) => const UnlockScreen()),
            (_) => false);
      });
    });
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final body = switch (_rail) {
      1 => const TrashScreen(),
      // v2.0.4: тап по тегу — фильтр списка заметок + переход на «Заметки»
      2 => TagsScreen(onUseTag: (name) {
          ref.read(notesProvider.notifier).setTagFilter({name});
          setState(() => _rail = 0);
        }),
      3 => const FoldersScreen(),
      4 => const SettingsScreen(),
      _ => NotesListScreen(
          selectedId: _selectedId,
          onSelect: (id) {
            if (wide) {
              setState(() => _selectedId = id);
            } else {
              Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => EditorScreen(noteId: id)));
            }
          },
          onEdit: (id) {
            if (wide) {
              setState(() => _selectedId = id);
            } else {
              Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) =>
                      EditorScreen(noteId: id, startEditing: true)));
            }
          },
        ),
    };
    if (!wide) {
      // v1.2 ФИЧА 1: на телефоне раньше не было пути в Настройки (rail только
      // в широком ответвлении) — верхний AppBar с шестерёнкой ведёт туда.
      return _scoped(Scaffold(
        appBar: AppBar(
          title: const Text('Заметки'),
          actions: [
            // v2.0.6: дубль замка снят — LockButton живёт в AppBar списка
            // (ряд поиска) и виден на всех ширинах; два замка друг под
            // другом были чистым дублированием.
            // v2.0.6: навигация в корзину ≠ строчное действие «в корзину»:
            // инвентарная коробка вместо delete_outline, чтобы не путать
            // экран-пункт с корзинами в строках заметок.
            IconButton(
              key: const Key('trash-entry'),
              icon: const Icon(Icons.inventory_2_outlined),
              tooltip: 'Корзина',
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const TrashScreen())),
            ),
            IconButton(
              key: const Key('settings-entry'),
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'Настройки',
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const SettingsScreen())),
            ),
            // v1.6: «О программе» рядом с настройками
            IconButton(
              key: const Key('about-entry'),
              icon: const Icon(Icons.info_outline),
              tooltip: 'О программе',
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const AboutScreen())),
            ),
          ],
        ),
        body: body,
        // v1.4.1: строка статуса (заметки/вес/синхронизация/сфера Диска)
        bottomNavigationBar: const SyncStatusBar(),
        floatingActionButton: _rail == 0
            ? FloatingActionButton(
                key: const Key('new-note'),
                // brief §3: standard FAB Icons.edit_note, radius 16 (M3 def)
                tooltip: 'Новая заметка',
                onPressed: () {
                  HapticFeedback.selectionClick();
                  _createNote(wide);
                },
                child: const Icon(Icons.edit_note))
            : null,
      ));
    }
    // v1.9.24: откат ландшафтных экспериментов (v1.9.22–23 сломали rail на
    // Huawei-планшете) — возвращаем подписи всегда. Вместо автоширины —
    // ПЕРЕТАСКИВАЕМЫЕ разделители: пользователь тянет полосу между
    // панелями, ширина сохраняется и восстанавливается при запуске.
    final _sz = MediaQuery.sizeOf(context);
    final railW = _paneW.rail ?? _railWidth(context);
    final midW = _paneW.mid ??
        (_rail == 4 ? (_sz.width >= 1000 ? 430.0 : 380.0) : 300.0);
    return _scoped(Scaffold(
      body: Row(
        children: [
          SizedBox(
            width: railW,
            child: NavigationRail(
              selectedIndex: _rail,
              onDestinationSelected: (i) => setState(() => _rail = i),
              extended: _sz.width >= 900,
              labelType: _sz.width >= 900
                  ? NavigationRailLabelType.none
                  : NavigationRailLabelType.all,
              destinations: const [
                NavigationRailDestination(
                    icon: Icon(Icons.edit_note), label: Text('Заметки')),
                // v2.0.6: инвентарная коробка, как и вход в корзину на
                // телефоне — delete_outline остаётся только строчным
                // действием «удалить заметку»
                NavigationRailDestination(
                    icon: Icon(Icons.inventory_2_outlined),
                    label: Text('Корзина')),
                NavigationRailDestination(
                    icon: Icon(Icons.label_outline), label: Text('Теги')),
                NavigationRailDestination(
                    icon: Icon(Icons.folder_outlined), label: Text('Папки')),
                NavigationRailDestination(
                    icon: Icon(Icons.settings_outlined),
                    label: Text('Настройки')),
              ],
              trailing: Expanded(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // v1.6: «О программе» под Настройками rail
                        // (about-entry существует и в узком AppBar — ветки
                        //  взаимоисключающие, коллизии в дереве нет)
                        IconButton(
                          key: const Key('about-entry'),
                          icon: const Icon(Icons.info_outline),
                          tooltip: 'О программе',
                          onPressed: () => Navigator.of(context)
                              .push(MaterialPageRoute(
                                  builder: (_) => const AboutScreen())),
                        ),
                        const SizedBox(height: 8),
                        // v2.0.6: единый key нового FAB в обеих ветках
                        FloatingActionButton(
                            key: const Key('new-note'),
                            heroTag: 'rail-new',
                            onPressed: () => _createNote(wide),
                            child: const Icon(Icons.add)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          // v1.9.24: ручка ширины левого столбца (все устройства)
          DragDividerV(
            key: const Key('drag-rail'),
            onDrag: (dx) => setState(() => _paneW = PaneWidths(
                rail: ((_paneW.rail ?? railW) + dx)
                    .clamp(PaneWidths.kRailRange.start,
                        PaneWidths.kRailRange.end),
                mid: _paneW.mid)),
            onEnd: () => PaneWidths.saveRail(_paneW.rail ?? railW),
          ),
          // v1.9.17: «Настройки» — широкий средний столбец по умолчанию;
          // пользовательская ширина (перетаскивание) перекрывает
          SizedBox(width: midW, child: body),
          // v1.9.24: ручка ширины среднего столбца (все устройства)
          DragDividerV(
            key: const Key('drag-mid'),
            onDrag: (dx) => setState(() => _paneW = PaneWidths(
                rail: _paneW.rail,
                mid: ((_paneW.mid ?? midW) + dx)
                    .clamp(PaneWidths.kMidRange.start,
                        PaneWidths.kMidRange.end))),
            onEnd: () => PaneWidths.saveMid(_paneW.mid ?? midW),
          ),
          Expanded(
            child: _rail == 0 && _selectedId != null
                // ключ по id: без него Flutter переиспользует старый State
                // редактора — контент первой заметки «залипал» при выборе
                // других (v1.9.19, планшетный режим)
                ? EditorScreen(
                    key: ValueKey('pane-editor-${_selectedId!}'),
                    noteId: _selectedId!)
                : Center(
                    child: Text('Выберите заметку',
                        style: Theme.of(context).textTheme.bodyMedium)),
          ),
        ],
      ),
    ));
  }

  /// v1.8.2 (рой): собственный ScaffoldMessenger под ShellScreen — баннер
  /// локального режима живёт в subtree оболочки: не лезет оверлеем поверх
  /// EditorScreen/UnlockScreen и гарантированно исчезает вместе с Shell.
  Widget _scoped(Widget child) => ScaffoldMessenger(
        key: const ValueKey('shell-messenger'),
        child: Builder(builder: (c) {
          _shellMessenger ??= ScaffoldMessenger.of(c);
          return child;
        }),
      );

  /// v1.9.20: ширина rail по самому длинному пункту + пара символов.
  /// v1.9.22: без подписей (extended/landscape) — компактно, под иконки.
  double _railWidth(BuildContext context, {bool withLabels = true}) {
    if (!withLabels) return 80.0;
    const labels = ['Заметки', 'Корзина', 'Теги', 'Папки', 'Настройки'];
    final ts = Theme.of(context).textTheme.labelMedium ??
        const TextStyle(fontSize: 12);
    double w = 0;
    for (final l in labels) {
      final tp = TextPainter(
          text: TextSpan(text: l, style: ts),
          textDirection: Directionality.of(context))
        ..layout();
      if (tp.width > w) w = tp.width;
    }
    // минимум, при котором длиннейшее название ещё влезает: 72 — стандарт
    // иконки extended, +12 запас справа (без «пары символов» сверху)
    return (72 + w + 12).clamp(80.0, 260.0);
  }

  Future<void> _createNote(bool wide) async {
    final id = await createEmptyNote(ref);
    if (!mounted) return;
    if (wide) {
      setState(() {
        _rail = 0;
        _selectedId = id;
      });
    } else {
      Navigator.of(context)
          .push(MaterialPageRoute(builder: (_) => EditorScreen(noteId: id)));
    }
  }
}
