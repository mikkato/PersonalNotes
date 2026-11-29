import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../crypto/biometric_unlock.dart';
import '../state/providers.dart';
import '../util/applog.dart';
import 'screens/editor_screen.dart';
import 'screens/folders_screen.dart';
import 'screens/notes_list.dart';
import 'screens/settings_screen.dart';
import 'screens/tags_screen.dart';
import 'screens/trash_screen.dart';
import 'screens/unlock_screen.dart';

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(notesProvider.notifier).refresh();
      ref.read(orchestratorProvider).syncNow();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // trigger (b): resume from paused (design §4)
    if (state == AppLifecycleState.resumed) {
      ref.read(orchestratorProvider).syncNow();
      return;
    }
    // v1.2 «автоблокировка»: любое ≠ resumed (paused/hidden/inactive), кроме
    // detached — роняем MK из памяти и закрываем витрину. RootGate слушает
    // lockedProvider и пушит UnlockScreen; pn.mk в secure storage остаётся
    // (фоновый WorkManager-синк не ломается).
    if (state == AppLifecycleState.detached) return;
    // Гейд: подтверждение device-PIN/пароля поднимает keyguard и ставит
    // приложение на паузу — это НЕ уход пользователя. Без гейда лок убивал
    // живой challenge (mk null ⇒ 'no-session', тумблер биометрии не включался).
    if (ref.read(biometricUnlockProvider).authInProgress) return;
    AppLog.i('lock', 'приложение свёрнуто/скрыто — блокировка');
    ref.read(mkSessionProvider).lockInMemory();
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
        ),
    };
    if (!wide) {
      // v1.2 ФИЧА 1: на телефоне раньше не было пути в Настройки (rail только
      // в широком ответвлении) — верхний AppBar с шестерёнкой ведёт туда.
      return Scaffold(
        appBar: AppBar(
          title: const Text('PersonalNotes'),
          actions: [
            IconButton(
              key: const Key('settings-entry'),
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'Настройки',
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const SettingsScreen())),
            ),
          ],
        ),
        body: body,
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
      );
    }
    return Scaffold(
      body: Row(
        children: [
          NavigationRail(
            selectedIndex: _rail,
            onDestinationSelected: (i) => setState(() => _rail = i),
            extended: MediaQuery.sizeOf(context).width >= 900,
            labelType: MediaQuery.sizeOf(context).width >= 900
                ? NavigationRailLabelType.none
                : NavigationRailLabelType.all,
            destinations: const [
              NavigationRailDestination(
                  icon: Icon(Icons.edit_note), label: Text('Заметки')),
              NavigationRailDestination(
                  icon: Icon(Icons.delete_outline), label: Text('Корзина')),
              NavigationRailDestination(
                  icon: Icon(Icons.label_outline), label: Text('Теги')),
              NavigationRailDestination(
                  icon: Icon(Icons.folder_outlined), label: Text('Папки')),
              NavigationRailDestination(
                  icon: Icon(Icons.settings_outlined), label: Text('Настройки')),
            ],
            trailing: Expanded(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: FloatingActionButton(
                      heroTag: 'rail-new',
                      onPressed: () => _createNote(wide),
                      child: const Icon(Icons.add)),
                ),
              ),
            ),
          ),
          const VerticalDivider(width: 1),
          SizedBox(width: 300, child: body),
          const VerticalDivider(width: 1),
          Expanded(
            child: _rail == 0 && _selectedId != null
                ? EditorScreen(noteId: _selectedId!)
                : Center(
                    child: Text('Выберите заметку',
                        style: Theme.of(context).textTheme.bodyMedium)),
          ),
        ],
      ),
    );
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
