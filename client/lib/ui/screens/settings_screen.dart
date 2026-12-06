import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/biometric_unlock.dart';
import '../../export/archive.dart';
import '../../state/migration.dart';
import '../../state/providers.dart';
import '../../sync/counting_transport.dart';
import '../../sync/orchestrator.dart';
import '../../sync/ping.dart';
import '../../util/applog.dart';
import '../user_error.dart';
import '../widgets/update_tile.dart';
import 'llm_endpoint_screen.dart';
import 'login_screen.dart';
import 'duplicates_screen.dart';
import 'local_storage_screen.dart';
import 'log_viewer_screen.dart';
import 'export_screen.dart';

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
            .showSnackBar(SnackBar(content: Text(userError(e))));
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

/// v1.2 ФИЧА 3: «Проверить соединение» — GET /api/sync/changes без токена.
/// 401 = сервер доступен, просто нужен вход (это успех). Результат — в
/// subtitle и SnackBar. ping инъективный для тестов.
class ConnectionTestTile extends ConsumerStatefulWidget {
  const ConnectionTestTile({super.key, this.ping = pingServer});
  final Future<({int ms, int status})> Function(String url,
      {String? token}) ping;

  @override
  ConsumerState<ConnectionTestTile> createState() => _ConnectionTestTileState();
}

class _ConnectionTestTileState extends ConsumerState<ConnectionTestTile> {
  String? _result;
  bool _busy = false;

  Future<void> _test() async {
    setState(() {
      _busy = true;
      _result = null;
    });
    String msg;
    try {
      final stored = await ref.read(daoProvider).metaGet('server_url');
      final String url = stored ?? ref.read(serverUrlProvider);
      // v1.3: пробуем живой токен (in-memory → stored → refresh). С ним
      // ответ 200 = «сессия активна, синхронизация возможна» вместо
      // пугающего «требуется вход» на заведомо авторизованном клиенте.
      final session = ref.read(mkSessionProvider);
      String? token = ref.read(accessTokenProvider) ?? await session.accessToken();
      if (token == null || token.isEmpty) {
        try {
          token = await session.ensureAccessToken(url, httpPostJson);
        } catch (_) {
          token = null; // ротация недоступна (нет сети/плагина) — честный пинг без токена
        }
        if (token != null) {
          ref.read(accessTokenProvider.notifier).state = token;
        }
      }
      final r = await widget.ping(url, token: token);
      AppLog.i('net', 'тест соединения: HTTP ${r.status} за ${r.ms} мс'
          '${token != null ? " (с токеном)" : " (без токена)"}');
      msg = switch (r.status) {
        < 400 => 'Сервер доступен, ${r.ms} мс — сессия активна, синхронизация возможна',
        401 => 'Сервер доступен, ${r.ms} мс — нет живой сессии, '
            'разблокируйте/approve вход заново',
        403 => 'Сервер доступен, ${r.ms} мс — доступ запрещён (403)',
        _ => 'Сервер ответил ${r.status}',
      };
    } catch (e) {
      AppLog.e('ui', 'connection test failed: $e');
      AppLog.i('net', 'тест соединения: недоступен — $e');
      msg = 'Сервер недоступен: ${userError(e)}';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _result = msg;
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        key: const Key('connection-test-snack'), content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    return ListTile(
      key: const Key('connection-test-tile'),
      title: const Text('Проверить соединение'),
      subtitle: Text(_result ?? 'GET /api/sync/changes — доступен ли сервер'),
      trailing: _busy
          ? const SizedBox(
              width: 24, height: 24, child: CircularProgressIndicator())
          : TextButton(
              key: const Key('connection-test-run'),
              onPressed: _test,
              child: const Text('Тест')),
    );
  }
}

/// v1.2 ФИЧА 5: диалог переезда — новый URL + пароль (email НЕ меняется:
/// MK = f(email, password), тот же пароль — тот же ключ).
Future<String?> _migrateDialog(BuildContext context) {
  final urlCtl = TextEditingController();
  final pwCtl = TextEditingController();
  String? errUrl;
  String? errPw;
  return showDialog<String>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, setDlg) => AlertDialog(
        title: const Text('Переезд на другой сервер'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const Key('migrate-url'),
              controller: urlCtl,
              keyboardType: TextInputType.url,
              // UI/UX Pro Max рой I4: ошибка привязана к полю, а не висит
              // снизу отвязанным текстом
              decoration: InputDecoration(
                  labelText: 'URL нового сервера', errorText: errUrl),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('migrate-password'),
              controller: pwCtl,
              obscureText: true,
              decoration:
                  InputDecoration(labelText: 'Пароль', errorText: errPw),
            ),
            const SizedBox(height: 8),
            const Text('email остаётся: тот же пароль, тот же ключ',
                style: TextStyle(fontSize: 12)),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('Отмена')),
          FilledButton(
              key: const Key('migrate-go'),
              onPressed: () async {
                final url = urlCtl.text.trim();
                // RE2026 S15 (risk register §8.2): только https — пароль
                // migrate-сервера не должен уходить по plaintext.
                if (!url.startsWith('https://')) {
                  setDlg(() {
                    errUrl = 'URL должен начинаться с https://';
                    errPw = null;
                  });
                  return;
                }
                if (pwCtl.text.isEmpty) {
                  setDlg(() {
                    errUrl = null;
                    errPw = 'Введите пароль';
                  });
                  return;
                }
                Navigator.pop(c, url);
              },
              child: const Text('Переехать')),
        ],
      ),
    ),
  ).then((url) {
    final pw = pwCtl.text;
    urlCtl.dispose();
    pwCtl.dispose();
    return url == null ? null : '$url\n$pw';
  });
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
          const ConnectionTestTile(),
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
                  'local' => 'локальный режим — без сервера',
                  'error' => 'ошибка синхронизации',
                  'no-session' => 'нет сессии',
                  _ => sync.dirtyCount > 0
                      ? 'ждёт отправки: ${sync.dirtyCount}'
                      : 'синхронизировано',
                }}'
                '${sync.conflictedCount > 0 ? ' · конфликтов: ${sync.conflictedCount}' : ''}'
                // MAJOR (UX-1): orchestrator stores raw stringified errors —
                // map to friendly RU before showing.
                '${sync.error != null ? ' · ошибка: ${userError(sync.error!)}' : ''}\n'
                'Передано: ↑${formatBytes(sync.bytesUp)} ↓${formatBytes(sync.bytesDown)}'
                ' (сессия ↑${formatBytes(CountingTransport.totalUp)}'
                ' ↓${formatBytes(CountingTransport.totalDown)})'),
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
          // v1.8.2: переключение режима прямо из настроек. Включение —
          // обратимое (данные не трогаются), поэтому без подтверждения;
          // выход — с подтверждением и возвратом на стартовый экран
          // настройки (LoginScreen): локальные заметки остаются на месте,
          // после входа на сервер dirty-строки уйдут в облако как обычно.
          if (ref.watch(localOnlyProvider).valueOrNull == true)
            ListTile(
              key: const Key('settings-exit-local-mode'),
              title: const Text('Выйти из локального режима'),
              subtitle: const Text('вернуться к работе с сервером; заметки '
                  'останутся на устройстве и загрузятся на сервер после входа'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                final yes = await showDialog<bool>(
                  context: context,
                  builder: (c) => AlertDialog(
                    key: const Key('settings-exit-local-dialog'),
                    title: const Text('Выйти из локального режима?'),
                    content: const Text(
                        'Синхронизация с сервером включится: заметки '
                        'останутся на устройстве, а после входа все '
                        'изменения загрузятся на сервер. Приложение откроет '
                        'экран входа.'),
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
                // ключ и токен не должны пережить смену режима —
                // разблокировка/вход произойдут заново на стартовом экране
                ref.read(mkSessionProvider).lockInMemory();
                ref.read(accessTokenProvider.notifier).state = null;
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
                  'синхронизация с сервером выключена'),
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
                  messenger.showSnackBar(const SnackBar(
                      key: Key('local-mode-enabled-snackbar'),
                      content: Text(
                          'Локальный режим включён — синхронизация выключена')));
                } catch (e) {
                  AppLog.e('auth', e);
                  messenger.showSnackBar(SnackBar(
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
                'потом уйдёт на сервер'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              final result = await FilePicker.platform.pickFiles(
                  type: FileType.custom, allowedExtensions: const ['json']);
              final path = result?.files.single.path;
              if (path == null || !context.mounted) return;
              final mk = ref.read(mkSessionProvider).mk;
              if (mk == null) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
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
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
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
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    key: const Key('import-snackbar'),
                    content: Text('Импортировано ${r.imported} '
                        '(новых ${r.added}, обновлено ${r.updated}), '
                        'пропущено ${r.skipped}')));
              }
            },
          ),
          const Divider(),
          // v1.2 ФИЧА 5: переезд на другой сервер (email+пароль те же).
          ListTile(
            key: const Key('migrate-server-tile'),
            title: const Text('Переезд на другой сервер'),
            subtitle: const Text('email и пароль те же — ключ не меняется'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              final combo = await _migrateDialog(context);
              if (combo == null || !context.mounted) return;
              final url = combo.split('\n').first;
              final pw = combo.split('\n').skip(1).join('\n');
              final email = await ref.read(daoProvider).metaGet('email');
              if (email == null) return;
              try {
                AppLog.i('migration', 'переезд на $url — проверяю креды');
                await migrateServer(
                    newUrl: url,
                    email: email,
                    password: pw,
                    deviceName: ref.read(settingsProvider).deviceName,
                    dao: ref.read(daoProvider),
                    session: ref.read(mkSessionProvider),
                    onAccess: (a) =>
                        ref.read(accessTokenProvider.notifier).state = a);
              } catch (e) {
                AppLog.e('ui', 'migrate failed: $e');
                AppLog.i('migration', 'переезд отменён: новый сервер отверг креды/сеть');
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                      key: Key('migrate-snackbar'),
                      content: Text(
                          'Новый сервер отклонил креды: неверный пароль или '
                          'сервер не знает этого пользователя')));
                }
                return;
              }
              ref.read(orchestratorProvider).syncNow();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                    key: Key('migrate-snackbar'),
                    content: Text('Сервер переключён, заметки выгружаются')));
              }
            },
          ),
          const Divider(),
          // v1.2 ФИЧА 7: двухшаговая зачистка локальной БД (ввод ОЧИСТИТЬ).
          ListTile(
            key: const Key('wipe-db-tile'),
            title: const Text('Очистить локальную базу'),
            subtitle: const Text('заметки, корзина, поиск — логины и ключ '
                'останутся; несохранённые изменения будут потеряны'),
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
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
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
              // подтверждением — случайный тап больше не выбрасывает в логин.
              final yes = await showDialog<bool>(
                context: context,
                builder: (c) => AlertDialog(
                  key: const Key('logout-dialog'),
                  title: const Text('Выйти?'),
                  content: const Text(
                      'Локальные ключи и сессии будут удалены. '
                      'Для входа снова понадобится пароль.'),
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
              ref.read(accessTokenProvider.notifier).state = null;
              ref.read(lockedProvider.notifier).state = true;
            },
          ),
        ],
      ),
    );
  }
}
