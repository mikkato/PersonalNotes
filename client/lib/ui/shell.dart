import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../crypto/biometric_unlock.dart';
import '../state/providers.dart';
import '../storage/local_storage.dart';
import '../util/applog.dart';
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

  /// v1.4 «как Bitwarden»: native-канал «был ли телефон заблокирован и
  /// разблокирован, пока мы стояли на паузе».
  static const _device = MethodChannel('pn/device');

  /// v1.8.2: мессенджер оболочки — баннер живёт в НЁМ, а не в корневом
  /// мессенджере MaterialApp: при уходе с экрана (UnlockScreen/выход из
  /// режима) вместе с ShellScreen исчезает и баннер (рой: висячий баннер
  /// с мёртвой кнопкой поверх экрана разблокировки).
  ScaffoldMessengerState? _shellMessenger;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
    // native-канал живёт только на Android (десктоп/тесты — обычный гейт)
    if (Platform.isAndroid) {
      try {
        deviceUnlocked =
            await _device.invokeMethod<bool>('consumeUnlock') ?? false;
      } catch (_) {
        // канал недоступен — считаем, что телефон не блокировали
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
      2 => const TagsScreen(),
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
            IconButton(
              key: const Key('trash-entry'),
              icon: const Icon(Icons.delete_outline),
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
    // v1.9.22: альбомный телефон (ширина > высоты) — rail только с
    // пиктограммами: подписи под иконками на ~360px высоты ломаются
    // на переносы. Планшет в обоих режимах — подписи как раньше.
    final _sz = MediaQuery.sizeOf(context);
    final landscapePhone = _sz.width > _sz.height && _sz.shortestSide < 600;
    final showLabels = !landscapePhone && _sz.width < 900;
    // v1.9.23: на альбомном телефоне 5 пунктов + хвост rail не влезают
    // в ~360px высоты — Корзина/Настройки/О программе переезжают в
    // тулбар, висящий НАД полем заметок (правая часть, под строкой
    // статуса); в rail остаются Заметки/Теги/Папки.
    final railVals = landscapePhone ? const [0, 2, 3] : const [0, 1, 2, 3, 4];
    final railIdx = railVals.indexOf(_rail);
    final allDests = <NavigationRailDestination>[
      const NavigationRailDestination(
          icon: Icon(Icons.edit_note), label: Text('Заметки')),
      const NavigationRailDestination(
          icon: Icon(Icons.delete_outline), label: Text('Корзина')),
      const NavigationRailDestination(
          icon: Icon(Icons.label_outline), label: Text('Теги')),
      const NavigationRailDestination(
          icon: Icon(Icons.folder_outlined), label: Text('Папки')),
      const NavigationRailDestination(
          icon: Icon(Icons.settings_outlined), label: Text('Настройки')),
    ];
    // тулбар справа над контентом: заголовок раздела + переходы, не
    // влезавшие в rail альбомного телефона
    final landToolbar = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              switch (_rail) {
                1 => 'Корзина',
                2 => 'Теги',
                3 => 'Папки',
                4 => 'Настройки',
                _ => 'Заметки',
              },
              key: const Key('land-title'),
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          IconButton(
            key: const Key('trash-entry'),
            icon: Icon(
                _rail == 1 ? Icons.delete : Icons.delete_outline),
            tooltip: 'Корзина',
            onPressed: () => setState(() => _rail = 1),
          ),
          IconButton(
            key: const Key('settings-entry'),
            icon: Icon(
                _rail == 4 ? Icons.settings : Icons.settings_outlined),
            tooltip: 'Настройки',
            onPressed: () => setState(() => _rail = 4),
          ),
          IconButton(
            key: const Key('about-entry'),
            icon: const Icon(Icons.info_outline),
            tooltip: 'О программе',
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const AboutScreen())),
          ),
        ],
      ),
    );
    return _scoped(Scaffold(
      body: SafeArea(
        child: Row(
          children: [
            // v1.9.20: ширина rail = самый длинный пункт + пара символов;
            // v1.9.22: в landscape — компактная ширина под иконки
            SizedBox(
              width: landscapePhone
                  ? 72.0
                  : _railWidth(context, withLabels: _sz.width < 900),
              child: NavigationRail(
                selectedIndex: railIdx < 0 ? null : railIdx,
                onDestinationSelected: (i) => setState(() => _rail = railVals[i]),
                extended: _sz.width >= 900,
                labelType: showLabels
                    ? NavigationRailLabelType.all
                    : NavigationRailLabelType.none,
                destinations: [
                  for (final v in railVals) allDests[v]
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
                          // (в альбомном телефоне — в тулбаре справа, v1.9.23)
                          if (!landscapePhone)
                            IconButton(
                              key: const Key('about-entry'),
                              icon: const Icon(Icons.info_outline),
                              tooltip: 'О программе',
                              onPressed: () => Navigator.of(context)
                                  .push(MaterialPageRoute(
                                      builder: (_) => const AboutScreen())),
                            ),
                          const SizedBox(height: 8),
                          FloatingActionButton(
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
            // v1.9.23: правая часть (только телефон в альбоме) — тулбар
            // висит над полем заметок; остальные режимы — без тулбара
            Expanded(
              child: Column(
                children: [
                  if (landscapePhone) landToolbar,
                  Expanded(
                    child: Row(
              children: [
                const VerticalDivider(width: 1),
                // v1.9.17: «Настройки» — широкий средний столбец: у тайлов длинные
                // заголовки/подзаголовки, на 300px они ломятся в кривые переносы.
                SizedBox(
                    width: _rail == 4
                        ? (MediaQuery.sizeOf(context).width >= 1000 ? 430.0 : 380.0)
                        : 300.0,
                    child: body),
                const VerticalDivider(width: 1),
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
                  ),
                ],
              ),
            ),
          ],
        ),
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
    // + пара символов запаса и иконка с отступами (72 — стандарт extended)
    final pad = (ts.fontSize ?? 12) * 2 + 24;
    return (72 + w + pad).clamp(80.0, 260.0);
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
