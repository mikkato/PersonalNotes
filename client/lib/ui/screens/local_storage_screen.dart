import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../state/providers.dart';
import '../../storage/local_storage.dart';
import '../../util/applog.dart';

/// v1.8.0: страница «Локальное хранилище». Появляется в настройках, когда при
/// стартовой настройке выбран режим «Хранить локально» (meta local_only=1).
/// Здесь: папка для экспортных файлов (SAF: выбор + постоянные права на
/// запись), состояние прав и локальная папка приложения.
class LocalStorageScreen extends ConsumerStatefulWidget {
  const LocalStorageScreen({super.key});

  @override
  ConsumerState<LocalStorageScreen> createState() =>
      _LocalStorageScreenState();
}

class _LocalStorageScreenState extends ConsumerState<LocalStorageScreen> {
  String? _folderUri;
  Map _info = const {};
  String? _appDir;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final dao = ref.read(daoProvider);
    final uri = await dao.metaGet('export_folder');
    final info = uri == null || uri.isEmpty
        ? const <String, dynamic>{}
        : await ref.read(localStorageProvider).folderInfo(uri);
    String? dir;
    try {
      dir = (await getApplicationDocumentsDirectory()).path;
    } catch (_) {
      // тесты/десктоп без плагина — не критично
    }
    if (!mounted) return;
    setState(() {
      _folderUri = (uri == null || uri.isEmpty) ? null : uri;
      _info = info;
      _appDir = dir;
    });
  }

  Future<void> _choose() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final uri = await ref.read(localStorageProvider).chooseFolder();
      if (uri == null) return; // отмена
      await ref.read(daoProvider).metaSet('export_folder', uri);
      await _load();
    } on PlatformException catch (e) {
      if (mounted) setState(() => _error = 'Система не дала папку: ${e.message}');
    } catch (e) {
      AppLog.e('storage', e);
      if (mounted) setState(() => _error = 'Не удалось выбрать папку');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _forget() async {
    final uri = _folderUri;
    if (uri == null || _busy) return;
    // M1: busy-гейт выставляется (как в _choose) — двойной тап исключён
    setState(() => _busy = true);
    try {
      await ref.read(localStorageProvider).forgetFolder(uri);
      await ref.read(daoProvider).metaDelete('export_folder');
    } catch (e) {
      AppLog.e('storage', e);
      if (mounted) setState(() => _error = 'Не удалось отозвать право');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final granted = _info['granted'] == true;
    final name = _info['name'] as String?;
    return Scaffold(
      appBar: AppBar(title: const Text('Локальное хранилище')),
      body: ListView(
        key: const Key('local-storage-list'),
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'Режим «Хранить локально»: заметки не отправляются на '
            'Яндекс.Диск. '
            'Регулярно делайте резервную копию — экспорт в папку ниже.',
            key: Key('local-storage-note'),
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 16),
          const Text('Папка для экспорта'),
          const SizedBox(height: 4),
          if (_folderUri == null)
            const Text('Не выбрана — экспорт предложит выбрать её при '
                'сохранении файла', key: Key('local-folder-none'))
          else ...[
            ListTile(
              key: const Key('local-folder-tile'),
              contentPadding: EdgeInsets.zero,
              title: Text(name ?? _folderUri!),
              subtitle: Text(
                granted
                    ? 'право на запись выдано (постоянно)'
                    : 'право на запись потеряно — выберите папку заново',
                key: const Key('local-folder-granted'),
                style: TextStyle(
                    color: granted ? null : cs.error, fontSize: 12),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                      key: const Key('local-folder-change'),
                      tooltip: 'Сменить папку',
                      icon: const Icon(Icons.drive_folder_upload_outlined),
                      onPressed: _busy ? null : _choose),
                  IconButton(
                      key: const Key('local-folder-forget'),
                      tooltip: 'Отозвать доступ к папке',
                      icon: const Icon(Icons.link_off),
                      onPressed: _forget),
                ],
              ),
            ),
          ],
          if (_folderUri != null)
            TextButton(
                key: const Key('local-folder-choose'),
                onPressed: _busy ? null : _choose,
                child: const Text('Выбрать другую папку…')),
          if (_folderUri == null)
            FilledButton.tonalIcon(
                key: const Key('local-folder-choose'),
                onPressed: _busy ? null : _choose,
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('Выбрать папку…')),
          if (_busy) ...[
            const SizedBox(height: 12),
            const LinearProgressIndicator(minHeight: 3),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!,
                  key: const Key('local-storage-error'),
                  style: TextStyle(color: cs.error)),
            ),
          const Divider(height: 32),
          const Text('Локальные данные приложения'),
          const SizedBox(height: 4),
          Text(
            _appDir ?? '—',
            key: const Key('local-app-dir'),
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 4),
          const Text(
            'База заметок и настройки шифрования лежат в приватном каталоге '
            'приложения и не видны другим программам.',
            style: TextStyle(fontSize: 12),
          ),
        ],
      ),
    );
  }
}
