import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show Uint8List;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../export/archive.dart';
import '../../state/providers.dart';
import '../../storage/local_storage.dart';
import '../user_error.dart';
import '../../util/applog.dart';
import '../snack.dart';

/// «Экспорт и архив» (local plaintext snapshots): JSON snapshot, Markdown
/// tree, and the combined .pnzip via share sheet. The screen must warn that
/// the archive is plaintext (E2EE ends at the file boundary — user choice).
///
/// Note unseal here mirrors NotesNotifier.refresh() (same in-thread unseal
/// over already-synced envelopes); design §7 pins only the Argon2-class work
/// to isolates, and there is none here.
class ExportScreen extends ConsumerStatefulWidget {
  const ExportScreen({super.key});

  @override
  ConsumerState<ExportScreen> createState() => _ExportScreenState();
}

class _ExportScreenState extends ConsumerState<ExportScreen> {
  bool _busy = false;
  int _progress = 0;
  String? _error;

  Future<List<ExportRecord>> _readRecords() async {
    final db = ref.read(databaseProvider);
    final mk = ref.read(mkSessionProvider).mk;
    if (mk == null) throw StateError('нужна разблокировка (MK)');
    final rows = await db.select(db.items).get();
    return recordsFromRows(
        [
          for (final r in rows)
            (
              id: r.id,
              kind: r.kind,
              envelope: r.bodyEnvelopeB64,
              openMeta: r.openMeta,
              version: r.version,
              dirty: r.dirty,
              updatedAt: r.updatedAt
            )
        ],
        mk);
  }

  Future<void> _run(String kind) async {
    setState(() {
      _busy = true;
      _error = null;
      _progress = 10;
    });
    try {
      final records = await _readRecords();
      if (!mounted) return;
      setState(() => _progress = 50);
      final dir = await getTemporaryDirectory();
      final md = exportMarkdown(records);
      String name;
      Uint8List bytes;
      switch (kind) {
        case 'json':
          name = 'PersonalNotes-export.json';
          bytes = utf8.encode(exportJsonSnapshot(records));
        case 'md':
          // markdown tree zipped so the share sheet can carry folders
          name = archiveFileName().replaceAll('.pnzip', '-md.zip');
          bytes = mdArchive(md);
        case 'enex':
          name = 'PersonalNotes-export.enex';
          bytes = exportEnex(records);
        default:
          name = archiveFileName();
          bytes = buildArchiveZip(records);
      }
      final tmp = File('${dir.path}/$name')..writeAsBytesSync(bytes);
      if (!mounted) return;
      setState(() => _progress = 100);
      // v1.8.0: «куда сохранить» — выбор папки сохранения экспортного файла.
      // Папка даётся SAF-грантом (страница «Локальное хранилище»); «Отправить»
      // сохраняет прежнее поведение share sheet.
      if (!mounted) return;
      final savedUri = await ref.read(daoProvider).metaGet('export_folder');
      if (!mounted) return;
      final choice = await showDialog<_SaveChoice>(
        context: context,
        builder: (c) => _SaveWhereDialog(name: name, folderUri: savedUri),
      );
      if (!mounted || choice == null) return;
      String doneMsg;
      if (choice.share) {
        await Share.shareXFiles([XFile(tmp.path, name: name)]);
        doneMsg = 'Экспортировано заметок: ${md.length} → $name';
      } else {
        final ls = ref.read(localStorageProvider);
        var uri = choice.folderUri ?? savedUri;
        if (choice.repick || uri == null || uri.isEmpty) {
          if (!mounted) return;
          final picked = await ls.chooseFolder();
          if (picked == null) return; // отмена системного выбора
          uri = picked;
          await ref.read(daoProvider).metaSet('export_folder', picked);
        }
        final path = await ls.writeExport(uri, name, srcPath: tmp.path);
        doneMsg = 'Сохранено в папку: $path';
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showPnSnack(SnackBar(
          key: const Key('export-snackbar'),
          content: Text(doneMsg)));
    } catch (e) {
      AppLog.e('ui', 'export failed: $e');
      if (mounted) {
        // StateError here is local ("нужна разблокировка") — actionable text
        // survives; LocalWriteError carries the native folder-write reason;
        // anything else goes through the transport mapper.
        setState(() => _error = e is StateError
            ? 'Экспорт не удался: ${e.message}'
            : e is LocalWriteError
                ? 'Не сохранилось: ${e.message}'
                : 'Экспорт не удался: ${userError(e)}');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final notes = ref.watch(notesProvider).notes.length;
    return Scaffold(
      appBar: AppBar(title: const Text('Экспорт и архив')),
      body: ListView(
        key: const Key('export-list'),
        padding: const EdgeInsets.all(16),
        children: [
          Text('Заметок для экспорта: $notes',
              key: const Key('export-count')),
          const SizedBox(height: 8),
          // plaintext warning (responsibility UI, рус., как баннеры D6)
          const Text(
            'Внимание: файлы экспорта хранятся и передаются ОТКРЫТЫМ ТЕКСТОМ — '
            'без шифрования. Не выкладывайте архив в общедоступные места.',
            key: Key('export-plaintext-warning'),
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                  key: const Key('export-json'),
                  onPressed: _busy ? null : () => _run('json'),
                  child: const Text('JSON')),
              FilledButton(
                  key: const Key('export-md'),
                  onPressed: _busy ? null : () => _run('md'),
                  child: const Text('Markdown')),
              FilledButton(
                  key: const Key('export-enex'),
                  onPressed: _busy ? null : () => _run('enex'),
                  child: const Text('ENEX')),
              FilledButton(
                  key: const Key('export-zip'),
                  onPressed: _busy ? null : () => _run('zip'),
                  child: const Text('Архив .zip')),
            ],
          ),
          if (_busy) ...[
            const SizedBox(height: 16),
            const LinearProgressIndicator(key: Key('export-progress')),
            const SizedBox(height: 4),
            Text('Обработка… $_progress%'),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!,
                  key: const Key('export-error'),
                  style:
                      TextStyle(color: Theme.of(context).colorScheme.error)),
            ),
        ],
      ),
    );
  }
}

/// Ответ диалога «Куда сохранить»: share-ш sheet, сохранение в [folderUri]
/// (или сначала сменить папку — [repick]).
class _SaveChoice {
  final bool share;
  final String? folderUri;
  final bool repick;
  const _SaveChoice.shareSheet()
      : share = true,
        folderUri = null,
        repick = false;
  const _SaveChoice.toFolder(this.folderUri, {this.repick = false})
      : share = false;
}

/// Человекочитаемое имя SAF-папки из URI (…tree/primary%3DDocuments%2FNotes).
String _folderDisplayName(String uri) {
  final last = uri.split('/').last;
  final decoded = Uri.decodeComponent(last);
  final i = decoded.lastIndexOf(':');
  return i >= 0 ? decoded.substring(i + 1) : decoded;
}

/// v1.8.0: «Куда сохранить» — выбор папки сохранения экспортного файла
/// (или обычный share sheet). Плотно, без декоративных отступов.
class _SaveWhereDialog extends StatelessWidget {
  final String name;
  final String? folderUri;
  const _SaveWhereDialog({required this.name, this.folderUri});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const Key('export-save-where'),
      title: const Text('Сохранить файл'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(name, style: const TextStyle(fontSize: 13)),
          if (folderUri != null && folderUri!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('папка: ${_folderDisplayName(folderUri!)}',
                key: const Key('export-folder-current'),
                style: const TextStyle(fontSize: 12)),
          ],
        ],
      ),
      actions: [
        // M2 (Material): второстепенные слева, primary — последней
        TextButton(
            key: const Key('export-save-share'),
            onPressed: () =>
                Navigator.pop(context, const _SaveChoice.shareSheet()),
            child: const Text('Отправить…')),
        TextButton(
            key: const Key('export-save-pick'),
            onPressed: () => Navigator.pop(
                context, _SaveChoice.toFolder(folderUri, repick: true)),
            child: Text(folderUri != null && folderUri!.isNotEmpty
                ? 'Другая папка…'
                : 'Выбрать папку…')),
        if (folderUri != null && folderUri!.isNotEmpty)
          FilledButton(
              key: const Key('export-save-folder'),
              onPressed: () =>
                  Navigator.pop(context, _SaveChoice.toFolder(folderUri)),
              child: const Text('Сохранить в папку')),
      ],
    );
  }
}
