import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../export/archive.dart';
import '../../state/providers.dart';
import '../user_error.dart';
import '../../util/applog.dart';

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
      switch (kind) {
        case 'json':
          name = 'PersonalNotes-export.json';
          File('${dir.path}/$name')
              .writeAsStringSync(exportJsonSnapshot(records));
        case 'md':
          // markdown tree zipped so the share sheet can carry folders
          name = archiveFileName().replaceAll('.pnzip', '-md.zip');
          File('${dir.path}/$name').writeAsBytesSync(mdArchive(md));
        default:
          name = archiveFileName();
          File('${dir.path}/$name').writeAsBytesSync(buildArchiveZip(records));
      }
      if (!mounted) return;
      setState(() => _progress = 100);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          key: const Key('export-snackbar'),
          content: Text('Экспортировано заметок: ${md.length} → $name')));
    } catch (e) {
      AppLog.e('ui', 'export failed: $e');
      if (mounted) {
        // StateError here is local ("нужна разблокировка") — actionable text
        // survives; anything else goes through the transport mapper.
        setState(() => _error = e is StateError
            ? 'Экспорт не удался: ${e.message}'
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
