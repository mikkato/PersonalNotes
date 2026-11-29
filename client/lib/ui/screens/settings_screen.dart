import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/biometric_unlock.dart';
import '../../state/providers.dart';
import '../../sync/orchestrator.dart';
import '../user_error.dart';
import 'export_screen.dart';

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
      } else {
        await dao.metaDelete('biometric_unlock');
        await session.wipeBiometricMk();
      }
    } catch (e) {
      debugPrint('biometric toggle failed: $e');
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
          SegmentedButton<String>(
            key: const Key('theme-selector'),
            segments: const [
              ButtonSegment(value: 'system', label: Text('Системная')),
              ButtonSegment(value: 'light', label: Text('Светлая')),
              ButtonSegment(value: 'dark', label: Text('Тёмная')),
              ButtonSegment(value: 'amoled', label: Text('AMOLED')),
            ],
            selected: {s.theme},
            onSelectionChanged: (sel) =>
                notifier.set(s.copyWith(theme: sel.first)),
          ),
          SwitchListTile(
              title: const Text('Размер шрифта'),
              subtitle: Text('${(s.fontScale * 100).round()}%'),
              value: s.fontScale > 1.0,
              onChanged: (v) =>
                  notifier.set(s.copyWith(fontScale: v ? 1.2 : 1.0))),
          ListTile(
            title: const Text('Длина строки'),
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
                  content: TextField(controller: ctl, autofocus: true),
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
            title: const Text('Синхронизация'),
            subtitle: Text('фаза: ${sync.phase}, курсор: ${sync.cursor}, '
                'dirty: ${sync.dirtyCount}'
                '${sync.conflictedCount > 0 ? ', конфликтов: ${sync.conflictedCount}' : ''}'
                // MAJOR (UX-1): orchestrator stores raw stringified errors —
                // map to friendly RU before showing.
                '${sync.error != null ? ', ошибка: ${userError(sync.error!)}' : ''}'),
            trailing: TextButton(
                onPressed: () => ref.read(orchestratorProvider).syncNow(),
                child: const Text('Синхронизировать')),
          ),
          const Divider(),
          const BiometricUnlockTile(),
          const Divider(),
          ListTile(
            key: const Key('export-archive-entry'),
            title: const Text('Экспорт и архив'),
            subtitle: const Text('JSON / Markdown / .zip — открытым текстом'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const ExportScreen())),
          ),
          const Divider(),
          ListTile(
            key: const Key('logout'),
            title: const Text('Выход'),
            textColor: Theme.of(context).colorScheme.error,
            onTap: () async {
              // SECURITY MAJOR: clear() left mk_unlock, pn.refresh,
              // pn.access and the biometric_unlock flag alive → biometric
              // unlock still granted full access after «logout». clearAll()
              // wipes MK + tokens + the biometric MK copy; the dao flag must
              // go too, and both biometric providers must re-read it so the
              // UnlockScreen button cannot resurrect from cached state.
              await ref.read(mkSessionProvider).clearAll();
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
