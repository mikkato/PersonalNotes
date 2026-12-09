import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/biometric_unlock.dart';
import '../../export/archive.dart';
import '../../import/file_importer.dart';
import '../../llm/llm_client.dart';
import '../../state/providers.dart';
import '../../sync/counting_transport.dart';
import '../../sync/orchestrator.dart';
import '../../speech/stt.dart';
import '../../speech/stt_settings_screen.dart';
import '../../storage/local_storage.dart';
import '../../util/applog.dart';
import '../user_error.dart';
import '../widgets/update_tile.dart';
import 'llm_endpoint_screen.dart';
import 'login_screen.dart';
import 'duplicates_screen.dart';
import 'local_storage_screen.dart';
import 'log_viewer_screen.dart';
import 'export_screen.dart';
import '../snack.dart';

/// v1.2 ФИЧА 7: двухшаговое подтверждение зачистки — предупреждение + ручной
/// ввод слова ОЧИСТИТЬ (защита от случайного тапа).
class _WipeDialog extends StatefulWidget {
  const _WipeDialog({super.key});

  @override
  State<_WipeDialog> createState() => _WipeDialogState();
}

class _WipeDialogState extends State<_WipeDialog> {
  final _ctl = TextEditingController();

  @override
  void initState() {
    super.initState();
    // UI/UX Pro Max рой C1: кнопка «Очистить» проверяла _ctl.text только в
    // build — без слушателя ввода она не активировалась никогда.
    _ctl.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Очистить локальную базу?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Все несохранённые изменения будут потеряны.'),
          const SizedBox(height: 12),
          TextField(
            key: const Key('wipe-confirm-field'),
            controller: _ctl,
            onSubmitted: (_) {
              if (_ctl.text.trim().toUpperCase() == 'ОЧИСТИТЬ') {
                Navigator.pop(context, true);
              }
            },
            decoration: const InputDecoration(labelText: 'Введите ОЧИСТИТЬ'),
          ),
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена')),
        FilledButton(
            key: const Key('wipe-confirm'),
            onPressed: _ctl.text.trim().toUpperCase() == 'ОЧИСТИТЬ'
                ? () => Navigator.pop(context, true)
                : null,
            child: const Text('Очистить')),
      ],
    );
  }
}

/// Biometric / device-PIN opt-in tile (spec 6). Settings lives behind the
/// gate, so the current session is already password-unlocked — mk_unlock is
/// captured from the live MK after one confirming system challenge. Enabling
/// without a live MK (edge case) is refused.
class BiometricUnlockTile extends ConsumerWidget {
  const BiometricUnlockTile({super.key});

  Future<void> _toggle(
      BuildContext context, WidgetRef ref, bool enable) async {
    final dao = ref.read(daoProvider);
    final session = ref.read(mkSessionProvider);
    try {
      // Both directions prompt the system sheet (spec: enabling AND disabling
      // require proof the human holds the device).
      await ref.read(biometricUnlockProvider).ensureAuthenticated();
      if (enable) {
        final mk = session.mk;
        if (mk == null) {
          throw const BiometricAuthFailed('no-session');
        }
        await session.storeBiometricMk(mk);
        await dao.metaSet('biometric_unlock', '1');
        AppLog.i('biometric', 'тумблер включён (челлендж пройден)');
      } else {
        await dao.metaDelete('biometric_unlock');
        await session.wipeBiometricMk();
        AppLog.i('biometric', 'тумблер выключён');
      }
    } catch (e) {
      AppLog.i('biometric', 'тумблер: челлендж не пройден — без изменений');
      AppLog.e('ui', 'biometric toggle failed: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showPnSnack(SnackBar(content: Text(userError(e))));
      }
      return;
    }
    ref.invalidate(biometricEnabledProvider);
    ref.invalidate(canBiometricUnlockProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final supported =
        ref.watch(deviceSupportsBiometricsProvider).valueOrNull ?? false;
    if (!supported) {
      return const ListTile(
        key: Key('biometric-unlock-tile'),
        title: Text('Разблокировка по пальцу или PIN'),
        subtitle: Text('Устройство не поддерживает'),
      );
    }
    final enabled = ref.watch(biometricEnabledProvider).valueOrNull ?? false;
    return SwitchListTile(
      key: const Key('biometric-unlock-tile'),
      title: const Text('Разблокировка по пальцу или PIN'),
      subtitle: const Text(
          'MK хранится в защищённом хранилище устройства; пароль остаётся запасным путём'),
      value: enabled,
      onChanged: (v) => _toggle(context, ref, v),
    );
  }
}

/// Settings (design §6): theme light/dark/AMOLED, font size, line length,
/// preview lines, device name, sync status/cursor, logout.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final sync = ref.watch(syncStatusProvider).valueOrNull ??
        const SyncStatus();
    return Scaffold(
      appBar: AppBar(title: const Text('Настройки')),
      body: ListView(
        key: const Key('settings-list'),
        children: [
          const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text('Тема', style: TextStyle(fontWeight: FontWeight.bold))),
          // v1.4: тема — только пиктограммы (текст убран по ТЗ волны)
          Padding(
            // UI/UX Pro Max рой M10: сегменты были на другой оси, чем
            // заголовок с отступом 16
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SegmentedButton<String>(
            key: const Key('theme-selector'),
            segments: const [
              ButtonSegment(
                  value: 'system',
                  icon: Icon(Icons.brightness_auto),
                  tooltip: 'Системная'),
              ButtonSegment(
                  value: 'light',
                  icon: Icon(Icons.light_mode_outlined),
                  tooltip: 'Светлая'),
              ButtonSegment(
                  value: 'dark',
                  icon: Icon(Icons.dark_mode_outlined),
                  tooltip: 'Тёмная'),
              ButtonSegment(
                  value: 'amoled',
                  icon: Icon(Icons.contrast),
                  tooltip: 'AMOLED'),
            ],
            selected: {s.theme},
            onSelectionChanged: (sel) =>
                notifier.set(s.copyWith(theme: sel.first)),
            ),
          ),
          // v1.4: размер шрифта — слайдер с шагом 25%: 75 / 100 / 125 / 150
          ListTile(
            key: const Key('font-scale-slider'),
            title: Text('Размер шрифта — ${(s.fontScale * 100).round()}%'),
            subtitle: Slider(
              min: 0.75,
              max: 1.5,
              divisions: 3,
              value: s.fontScale.clamp(0.75, 1.5),
              label: '${(s.fontScale * 100).round()}%',
              onChanged: (v) => notifier.set(s.copyWith(fontScale: v)),
            ),
          ),
          ListTile(
            title: Text('Длина строки — ${s.lineLength} симв.'),
            subtitle: Slider(
                min: 40,
                max: 160,
                value: s.lineLength.toDouble().clamp(40, 160),
                onChanged: (v) =>
                    notifier.set(s.copyWith(lineLength: v.round()))),
          ),
          ListTile(
              title: const Text('Строк превью в списке'),
              trailing: DropdownButton<int>(
                value: s.previewLines,
                items: const [
                  DropdownMenuItem(value: 1, child: Text('1')),
                  DropdownMenuItem(value: 2, child: Text('2')),
                  DropdownMenuItem(value: 3, child: Text('3')),
                ],
                onChanged: (v) => v != null
                    ? notifier.set(s.copyWith(previewLines: v))
                    : null,
              )),
          ListTile(
            title: const Text('Имя устройства'),
            subtitle: Text(s.deviceName),
            trailing: const Icon(Icons.edit_outlined),
            onTap: () async {
              final ctl = TextEditingController(text: s.deviceName);
              final name = await showDialog<String>(
                context: context,
                builder: (c) => AlertDialog(
                  content: TextField(
                      controller: ctl,
                      autofocus: true,
                      // UI/UX Pro Max рой I3: поле было без подписи
                      decoration:
                          const InputDecoration(labelText: 'Имя устройства')),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(c),
                        child: const Text('Отмена')),
                    FilledButton(
                        onPressed: () => Navigator.pop(c, ctl.text),
                        child: const Text('ОК')),
                  ],
                ),
              );
              if (name != null && name.trim().isNotEmpty) {
                await notifier.set(s.copyWith(deviceName: name.trim()));
                final dao = ref.read(daoProvider);
                await dao.metaSet('device_name', name.trim());
              }
            },
          ),
          const Divider(),
          ListTile(
            key: const Key('settings-llm'),
            leading: const Icon(Icons.auto_awesome_outlined),
            title: const Text('ИИ-ассистент'),
            subtitle: Text(ref
                    .watch(llmSettingsProvider)
                    .configured
                ? 'вкл: ${Uri.tryParse(ref.watch(llmSettingsProvider).baseUrl)?.host ?? ''} · ${ref.watch(llmSettingsProvider).model}'
                : 'выкл — заметки никуда не отправляются'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const LlmEndpointScreen())),
          ),
          const Divider(),
          // v1.9.7: диктовка (локальный STT, push-to-talk)
          ListTile(
            key: const Key('settings-stt'),
            leading: const Icon(Icons.mic_off_outlined),
            title: const Text('Диктовка'),
            subtitle: Text(ref.watch(sttSettingsProvider).enabled
                ? 'вкл — микрофон в редакторе заметок'
                : 'выкл — распознавание речи на устройстве'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const SttSettingsScreen())),
          ),
          const Divider(),
          ListTile(
            key: const Key('settings-duplicates'),
            leading: const Icon(Icons.copy_all_outlined),
            title: const Text('Похожие заметки'),
            subtitle: const Text(
                'локальный поиск повторов — без сети и ИИ'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const DuplicatesScreen())),
          ),
          const Divider(),
          ListTile(
            title: const Text('Синхронизация'),
            // UI/UX Pro Max рой M4: без жаргона (курсор/dirty/фаза-enum) —
            // человекочитаемое состояние + счётчики отдельной строкой
            subtitle: Text(
                'Состояние: ${switch (sync.phase) {
                  'syncing' => 'синхронизация…',
                  'offline' => 'офлайн',
                  'local' => 'локальный режим — без диска',
                  'error' => 'ошибка синхронизации',
                  _ => sync.dirtyCount > 0
                      ? 'ждёт отправки: ${sync.dirtyCount}'
                      : 'синхронизировано',
                }}'
                '${sync.conflictedCount > 0 ? ' · конфликтов: ${sync.conflictedCount}' : ''}'
                // MAJOR (UX-1): orchestrator stores raw stringified errors —
                // map to friendly RU before showing.
                '${sync.error != null ? ' · ошибка: ${userError(sync.error!)}' : ''}\n'
                'Передано: ↑${formatBytes(sync.bytesUp)} ↓${formatBytes(sync.bytesDown)}'
                ' (за сеанс ↑${formatBytes(CountingDiskTransport.totalUp)}'
                ' ↓${formatBytes(CountingDiskTransport.totalDown)})'),
            trailing: TextButton(
                onPressed: () => ref.read(orchestratorProvider).syncNow(),
                child: const Text('Синхронизировать')),
          ),
          const Divider(),
          const BiometricUnlockTile(),
          const Divider(),
          ListTile(
            key: const Key('log-viewer-entry'),
            title: const Text('Журнал процессов'),
            subtitle:
                const Text('что делало приложение; сохранение в файл'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const LogViewerScreen())),
          ),
          const Divider(),
          // v1.8.0: появляется только если выбран режим «Хранить локально».
          if (ref.watch(localOnlyProvider).valueOrNull == true)
            ListTile(
              key: const Key('settings-local-storage'),
              title: const Text('Локальное хранилище'),
              subtitle: const Text('папка для экспорта, права доступа, '
                  'локальные данные'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const LocalStorageScreen())),
            ),
          // v1.8.2 → disk revision: переключение режима прямо из настроек.
          // Включение — обратимое (данные не трогаются), поэтому без
          // подтверждения; выход — с подтверждением и возвратом на стартовый
          // экран: локальные заметки остаются на месте, после ввода
          // токена диска dirty-строки уйдут в контейнер как обычно.
          if (ref.watch(localOnlyProvider).valueOrNull == true)
            ListTile(
              key: const Key('settings-exit-local-mode'),
              title: const Text('Выйти из локального режима'),
              subtitle: const Text('вернуться к синхронизации с Яндекс.Диском; '
                  'заметки останутся на устройстве и загрузятся в контейнер '
                  'после ввода токена'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                final yes = await showDialog<bool>(
                  context: context,
                  builder: (c) => AlertDialog(
                    key: const Key('settings-exit-local-dialog'),
                    title: const Text('Выйти из локального режима?'),
                    content: const Text(
                        'Синхронизация с Яндекс.Диском включится: заметки '
                        'останутся на устройстве, а после задания токена все '
                        'изменения загрузятся в контейнер. Приложение откроет '
                        'экран настройки.'),
                    actions: [
                      TextButton(
                          key: const Key('settings-exit-local-cancel'),
                          onPressed: () => Navigator.pop(c, false),
                          child: const Text('Отмена')),
                      FilledButton(
                          key: const Key('settings-exit-local-confirm'),
                          // рой: «Выйти» на этом экране уже занят выходом
                          // из аккаунта — кнопка называет конкретное действие
                          onPressed: () => Navigator.pop(c, true),
                          child: const Text('Выйти из режима')),
                    ],
                  ),
                );
                if (yes != true || !context.mounted) return;
                await ref.read(daoProvider).metaDelete('local_only');
                ref.invalidate(localOnlyProvider);
                // ключ не должен пережить смену режима —
                // разблокировка/вход произойдут заново на стартовом экране
                ref.read(mkSessionProvider).lockInMemory();
                AppLog.i('auth',
                    'локальный режим выключен из настроек — возврат на экран настройки');
                if (!context.mounted) return;
                Navigator.of(context).pushAndRemoveUntil(
                    MaterialPageRoute(builder: (_) => const LoginScreen()),
                    (_) => false);
              },
            )
          else
            SwitchListTile(
              key: const Key('settings-enable-local-mode'),
              title: const Text('Хранить локально'),
              subtitle: const Text('заметки не покидают устройство; '
                  'синхронизация с Яндекс.Диском выключена'),
              value: false,
              onChanged: (v) async {
                if (!v) return;
                // рой: тумблер одноразовый (value:false) — без обратной связи
                // включение выглядело бы тишиной, а ошибка — зависшей строкой
                final messenger = ScaffoldMessenger.of(context);
                try {
                  await ref.read(daoProvider).metaSet('local_only', '1');
                  AppLog.i('auth',
                      'локальный режим включён из настроек — сеть отключена');
                  ref.invalidate(localOnlyProvider);
                  messenger.showPnSnack(const SnackBar(
                      key: Key('local-mode-enabled-snackbar'),
                      content: Text(
                          'Локальный режим включён — синхронизация выключена')));
                } catch (e) {
                  AppLog.e('auth', e);
                  messenger.showPnSnack(SnackBar(
                      content: Text('Не удалось включить: ${userError(e)}')));
                }
              },
            ),
          const Divider(),
          ListTile(
            key: const Key('export-archive-entry'),
            title: const Text('Экспорт и архив'),
            subtitle: const Text('JSON / Markdown / .zip — открытым текстом'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const ExportScreen())),
          ),
          // v1.2 ФИЧА 6: импорт JSON-снимка (формат exportJsonSnapshot).
          ListTile(
            key: const Key('import-json-tile'),
            title: const Text('Импорт из JSON-снимка'),
            subtitle: const Text('файл PersonalNotes-export.json → локально, '
                'потом уйдёт в контейнер на Диске'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              // v1.9.7: пикер файла = чужая активность → paused → сброс MK →
              // «Нужна разблокировка (пароль)» вместо импорта. Guard не даёт
              // ключу уйти из памяти; restore() — страховка, если пауза всё
              // же случилась (устройство разблокировано, диалог закрыт).
              final result = await LocalStorage.duringForeignActivity(
                  () => FilePicker.platform.pickFiles(
                      type: FileType.custom,
                      allowedExtensions: const ['json']));
              final path = result?.files.single.path;
              if (path == null || !context.mounted) return;
              final session = ref.read(mkSessionProvider);
              if (session.mk == null) await session.restore();
              if (session.mk == null) {
                ScaffoldMessenger.of(context).showPnSnack(const SnackBar(
                    content: Text('Нужна разблокировка (пароль)')));
                return;
              }
              String text;
              List<ExportRecord> records;
              try {
                text = await File(path).readAsString();
                records = parseSnapshot(text);
              } catch (e) {
                AppLog.e('ui', 'import parse failed: $e');
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showPnSnack(const SnackBar(
                      key: Key('import-snackbar'),
                      content: Text('Файл не похож на снимок PersonalNotes')));
                }
                return;
              }
              final r =
                  await ref.read(orchestratorProvider).importRecords(records);
              AppLog.i('import',
                  'импорт JSON: +${r.added} новых, ~${r.updated} обновлено, пропущено ${r.skipped}');
              await ref.read(notesProvider.notifier).refresh();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showPnSnack(SnackBar(
                    key: const Key('import-snackbar'),
                    content: Text('Импортировано ${r.imported} '
                        '(новых ${r.added}, обновлено ${r.updated}), '
                        'пропущено ${r.skipped}')));
              }
            },
          ),
          const Divider(),
          // v1.9.12: импорт произвольного файла (JSON/TXT/MD). Разбиение на
          // заметки по смыслу: через LLM (с прогресс-оверлеем), при недоступ-
          // ности ИИ — встроенный офлайн-шаблонизатор.
          ListTile(
            key: const Key('import-file-tile'),
            title: const Text('Имортировать файл (JSON / TXT / MD)'),
            subtitle: const Text('SimpleNote, выгрузки, конспекты — ИИ разобьёт '
                'на заметки по смыслу; без ИИ — разбор по заголовкам/записям'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _importAnyFile(context, ref),
          ),
          const Divider(),
          // disk revision: конфиг диска вместо «переезда на сервер» — путь
          // контейнера + замена OAuth-токена (токен в secure storage).
          ListTile(
            key: const Key('disk-settings-tile'),
            title: const Text('Яндекс.Диск'),
            subtitle: FutureBuilder<String?>(
              future: ref.read(daoProvider).metaGet('disk_file'),
              builder: (context, snap) => Text(snap.data ?? kDiskFileDefault),
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              final dao = ref.read(daoProvider);
              final pathCtl = TextEditingController(
                  text: await dao.metaGet('disk_file') ?? kDiskFileDefault);
              final tokenCtl = TextEditingController();
              final ok = await showDialog<bool>(
                context: context,
                builder: (c) => AlertDialog(
                  key: const Key('disk-settings-dialog'),
                  title: const Text('Контейнер на Яндекс.Диске'),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TextField(
                        key: const Key('disk-path-field'),
                        controller: pathCtl,
                        decoration: const InputDecoration(
                            labelText: 'Путь к файлу контейнера'),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        key: const Key('disk-token-field'),
                        controller: tokenCtl,
                        obscureText: true,
                        decoration: const InputDecoration(
                            labelText:
                                'Новый OAuth-токен (пусто — оставить)'),
                      ),
                    ],
                  ),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(c, false),
                        child: const Text('Отмена')),
                    FilledButton(
                        key: const Key('disk-settings-save'),
                        onPressed: () => Navigator.pop(c, true),
                        child: const Text('Сохранить')),
                  ],
                ),
              );
              if (ok != true || !context.mounted) return;
              final path = pathCtl.text.trim();
              if (path.isNotEmpty) await dao.metaSet('disk_file', path);
              final token = tokenCtl.text.trim();
              if (token.isNotEmpty) {
                await ref.read(mkSessionProvider).saveDiskToken(token);
              }
              pathCtl.dispose();
              tokenCtl.dispose();
              ref.read(orchestratorProvider).syncNow();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showPnSnack(const SnackBar(
                    key: Key('disk-settings-snackbar'),
                    content: Text('Настройки Яндекс.Диска сохранены')));
              }
            },
          ),
          const Divider(),
          // v1.2 ФИЧА 7: двухшаговая зачистка локальной БД (ввод ОЧИСТИТЬ).
          ListTile(
            key: const Key('wipe-db-tile'),
            title: const Text('Очистить локальную базу'),
            subtitle: const Text('заметки, корзина, поиск — мастер-ключ и '
                'токен Диска останутся; несохранённые изменения будут '
                'потеряны'),
            textColor: Theme.of(context).colorScheme.error,
            onTap: () async {
              final ok = await showDialog<bool>(
                  context: context,
                  builder: (c) => _WipeDialog(key: Key('wipe-dialog')));
              if (ok != true || !context.mounted) return;
              await ref.read(daoProvider).wipeAllLocal();
              AppLog.i('wipe', 'локальная база очищена (заметки/корзина/FTS; ключи целы)');
              await ref.read(notesProvider.notifier).refresh();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showPnSnack(const SnackBar(
                    key: Key('wipe-snackbar'),
                    content: Text('Локальная база очищена')));
              }
            },
          ),
          const Divider(),
          const UpdateTile(),
          const Divider(),
          ListTile(
            key: const Key('logout'),
            title: const Text('Выход'),
            textColor: Theme.of(context).colorScheme.error,
            onTap: () async {
              // UI/UX Pro Max рой C2: деструктивное действие (удаление MK,
              // токенов, биометрической копии и ключа LLM) теперь с
              // подтверждением — случайный тап больше не выбрасывает на экран
              // настройки.
              final yes = await showDialog<bool>(
                context: context,
                builder: (c) => AlertDialog(
                  key: const Key('logout-dialog'),
                  title: const Text('Выйти?'),
                  content: const Text(
                      'С этого устройства будут удалены мастер-ключ, токен '
                      'Яндекс.Диска и биометрическая копия. Заметки в '
                      'контейнере на Диске не пострадают. Для входа снова '
                      'понадобится мастер-пароль.'),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(c, false),
                        child: const Text('Отмена')),
                    FilledButton(
                        key: const Key('logout-confirm'),
                        onPressed: () => Navigator.pop(c, true),
                        child: const Text('Выйти')),
                  ],
                ),
              );
              if (yes != true || !context.mounted) return;
              // SECURITY MAJOR: clear() left mk_unlock, pn.refresh,
              // pn.access and the biometric_unlock flag alive → biometric
              // unlock still granted full access after «logout». clearAll()
              // wipes MK + tokens + the biometric MK copy; the dao flag must
              // go too, and both biometric providers must re-read it so the
              // UnlockScreen button cannot resurrect from cached state.
              await ref.read(mkSessionProvider).clearAll();
              AppLog.i('auth', 'выход — локальные ключи удалены');
              // v1.7.3/v1.7.9: ключ И черновик ключа LLM-провайдера не должны
              // пережить выход. wipe() стирает оба (pn.llm_key + pn.llm_key_draft;
              // setApiKey('') черновик не трогал — секрет всплывал на странице
              // эндпоинта после повторного входа).
              // best-effort с таймаутом: вне Android канал плагина может и
              // не ответить — logout не должен на этом зависать)
              try {
                await ref.read(llmSettingsStoreProvider).wipe();
              } catch (e) {
                AppLog.e('llm', e);
              }
              await ref.read(daoProvider).metaDelete('biometric_unlock');
              ref.invalidate(biometricEnabledProvider);
              ref.invalidate(canBiometricUnlockProvider);
              // v1.9.6: явная блокировка из настроек закрывает и окно
              // разблокировки — иначе resumed молча вернул бы MK
              ref.read(unlockGraceUntilProvider.notifier).state = null;
              ref.read(lockedProvider.notifier).state = true;
            },
          ),
        ],
      ),
    );
  }
}

// ---------------- v1.9.12: импорт произвольного файла -----------------

/// Импорт JSON/TXT/MD. Структурированный JSON (SimpleNote, массив записей)
/// разбирается детерминированным шаблонизатором — мгновенно и без риска
/// исказить текст. Произвольный TXT/MD прогоняется через ИИ, но модель
/// получает ТОЛЬКО номера строк и возвращает ТОЛЬКО границы заметок — тела
/// вырезаются из оригинала локально. Контекст модели определяется запросом
/// к /model/info (максимум, который она допускает). Оверлей показывает
/// честный прогресс-бар. Без ИИ — шаблонизатор для всех форматов.
Future<void> _importAnyFile(BuildContext context, WidgetRef ref) async {
  final result = await LocalStorage.duringForeignActivity(
      () => FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowedExtensions: const ['json', 'txt', 'md']));
  final picked = result?.files.single;
  final path = picked?.path;
  if (path == null || !context.mounted) return;
  void sn(String msg) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showPnSnack(SnackBar(
        key: const Key('import-file-snackbar'), content: Text(msg)));
  }

  final session = ref.read(mkSessionProvider);
  if (session.mk == null) await session.restore();
  if (session.mk == null) {
    sn('Нужна разблокировка (пароль)');
    return;
  }
  String raw;
  try {
    raw = await File(path).readAsString();
  } catch (_) {
    sn('Не удалось прочитать файл');
    return;
  }
  if (raw.trim().isEmpty) {
    sn('Файл пустой');
    return;
  }
  final filename = picked!.name;

  final status = ValueNotifier<String>('Готовлю файл…');
  final frac = ValueNotifier<double?>(0);
  ImportOutcome? outcome;
  String? failure;

  Future<void> run() async {
    try {
      // 1) структурированный JSON — шаблонизатор, ИИ не нужен
      List<ImportNoteDraft>? structured;
      final looksJson = filename.toLowerCase().endsWith('.json') ||
          raw.trimLeft().startsWith('{') ||
          raw.trimLeft().startsWith('[');
      if (looksJson) {
        frac.value = 0.2;
        try {
          structured = fromJson(raw);
        } catch (_) {
          structured = null;
        }
      }
      if (structured != null && structured.isNotEmpty) {
        frac.value = 1;
        outcome = ImportOutcome(draftsToRecords(structured), 'template');
        return;
      }
      // 2) произвольный текст — ИИ-скрипт разбиения по границам строк
      final llm = ref.read(llmClientProvider);
      final settings = ref.read(llmSettingsProvider);
      String? fallbackReason;
      if (llm != null && settings.configured) {
        try {
          final apiKey =
              await ref.read(llmSettingsProvider.notifier).apiKey() ?? '';
          status.value = 'Узнаю лимит контекста модели…';
          frac.value = 0.05;
          final ctx = await llm.discoverContext(
              baseUrl: settings.baseUrl,
              apiKey: apiKey,
              model: settings.model);
          final budget = budgetFromContext(
              maxInputTokens: ctx.maxInput, maxOutputTokens: ctx.maxOutput);
          final drafts = await splitViaLlm(
            text: raw,
            budgetChars: budget,
            onProgress: (f, stage) {
              frac.value = 0.05 + 0.9 * f;
              status.value = stage;
            },
            llm: (chunk) async {
              final reply = await llm.send(
                  baseUrl: settings.baseUrl,
                  apiKey: apiKey,
                  model: settings.model,
                  system: boundarySystemPrompt,
                  temperature: 0,
                  maxTokens: 2000,
                  messages: [
                    {'role': 'user', 'content': chunk}
                  ]);
              return (text: reply.text, finish: reply.finishReason);
            },
          );
          frac.value = 1;
          outcome = ImportOutcome(draftsToRecords(drafts), 'llm');
          return;
        } on LlmError catch (e) {
          AppLog.i('import', 'LLM недоступен, шаблонизатор: $e');
          fallbackReason = 'ИИ недоступен (${e.kind})';
        } catch (e) {
          AppLog.e('import', e);
          fallbackReason = 'ИИ не смог разобрать файл';
        }
      } else {
        fallbackReason = llm == null
            ? 'ИИ-ассистент не настроен'
            : 'ИИ выключен';
      }
      // 3) резервный путь — офлайн-шаблонизатор
      status.value = 'Разбираю встроенным шаблоном…';
      frac.value = 0.9;
      outcome = ImportOutcome(
          draftsToRecords(templateize(filename, raw)),
          'template',
          '$fallbackReason — файл разбит встроенным шаблоном '
              '(заголовки/записи), текст не изменялся');
      frac.value = 1;
    } catch (e) {
      AppLog.e('import', e);
      failure = 'Файл не удалось разобрать: $e';
    }
  }

  final done = run();
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _ImportProgressDialog(status: status, frac: frac, done: done),
  );
  status.dispose();
  frac.dispose();
  if (failure != null) {
    sn(failure!);
    return;
  }
  final oc = outcome!;
  if (oc.records.isEmpty) {
    sn('В файле не нашлось содержимого для заметок');
    return;
  }
  final r = await ref.read(orchestratorProvider).importRecords(oc.records);
  AppLog.i('import',
      'импорт файла $filename via ${oc.via}: +${r.added} новых, ~${r.updated}, пропущено ${r.skipped}');
  await ref.read(notesProvider.notifier).refresh();
  final base = 'Добавлено заметок: ${r.added} (обновлено ${r.updated}, '
      'пропущено ${r.skipped})';
  sn(oc.warning == null ? base : '$base. ${oc.warning}');
}

class _ImportProgressDialog extends StatefulWidget {
  final ValueNotifier<String> status;
  final ValueNotifier<double?> frac;
  final Future<void> done;
  const _ImportProgressDialog(
      {required this.status, required this.frac, required this.done});

  @override
  State<_ImportProgressDialog> createState() => _ImportProgressDialogState();
}

class _ImportProgressDialogState extends State<_ImportProgressDialog> {
  @override
  void initState() {
    super.initState();
    widget.done.whenComplete(() {
      if (mounted) Navigator.of(context).pop();
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AlertDialog(
        key: const Key('import-file-progress'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ValueListenableBuilder<String>(
                valueListenable: widget.status,
                builder: (_, s, __) => Text(s)),
            const SizedBox(height: 12),
            ValueListenableBuilder<double?>(
                valueListenable: widget.frac,
                builder: (_, f, __) => LinearProgressIndicator(
                    key: const Key('import-file-bar'),
                    value: f,
                    minHeight: 6)),
          ],
        ),
      ),
    );
  }
}
