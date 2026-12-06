/// Единый диалог «Контейнер на Яндекс.Диске»: путь контейнера + замена
/// OAuth-токена (токен живёт в secure storage). Извлечён из SettingsScreen,
/// чтобы точка смены токена была доступна и из списка заметки (баннер
/// «токен диска недействителен» после 401/403), а не только из настроек.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../../sync/orchestrator.dart';
import '../../util/applog.dart';

/// Показывает диалог; возвращает true, если что-то изменили и sync запущен.
Future<bool> showDiskSettingsDialog(BuildContext context, WidgetRef ref) async {
  final dao = ref.read(daoProvider);
  final pathCtl =
      TextEditingController(text: await dao.metaGet('disk_file') ?? kDiskFileDefault);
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
            decoration: const InputDecoration(labelText: 'Путь к файлу контейнера'),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('disk-token-field'),
            controller: tokenCtl,
            obscureText: true,
            decoration: const InputDecoration(
                labelText: 'Новый OAuth-токен (пусто — оставить)'),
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
  if (ok != true) {
    pathCtl.dispose();
    tokenCtl.dispose();
    return false;
  }
  final path = pathCtl.text.trim();
  if (path.isNotEmpty) await dao.metaSet('disk_file', path);
  final token = tokenCtl.text.trim();
  if (token.isNotEmpty) {
    await ref.read(mkSessionProvider).saveDiskToken(token);
    AppLog.i('auth', 'OAuth-токен диска обновлён — возобновляю синхронизацию');
  }
  pathCtl.dispose();
  tokenCtl.dispose();
  ref.read(orchestratorProvider).syncNow();
  return true;
}
