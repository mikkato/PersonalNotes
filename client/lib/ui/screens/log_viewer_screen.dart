/// v1.3: экран журнала процессов + сохранение в файл (share) и очистка.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../util/applog.dart';
import '../snack.dart';

class LogViewerScreen extends StatefulWidget {
  const LogViewerScreen({super.key});

  @override
  State<LogViewerScreen> createState() => _LogViewerScreenState();
}

class _LogViewerScreenState extends State<LogViewerScreen> {
  List<String> _lines = const [];
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _refresh();
    AppLog.addListener(_refresh);
  }

  @override
  void dispose() {
    AppLog.removeListener(_refresh);
    _scroll.dispose();
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    setState(() => _lines = AppLog.snapshot());
    // держим низ списка видимым (живой хвост)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _save() async {
    try {
      final dir = await getTemporaryDirectory();
      final stamp = DateTime.now().toIso8601String().substring(0, 19);
      final f = File('${dir.path}/pn-logs-$stamp.txt');
      await f.writeAsString(AppLog.dump());
      await Share.shareXFiles([XFile(f.path, mimeType: 'text/plain')],
          subject: 'PersonalNotes журнал $stamp');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showPnSnack(
            SnackBar(content: Text('Не удалось сохранить: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Журнал процессов'),
        actions: [
          IconButton(
            key: const Key('log-copy'),
            tooltip: 'Копировать всё',
            icon: const Icon(Icons.copy_all_outlined),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: AppLog.dump()));
              if (mounted) {
                ScaffoldMessenger.of(context).showPnSnack(
                    const SnackBar(content: Text('Журнал скопирован')));
              }
            },
          ),
          IconButton(
            key: const Key('log-save'),
            tooltip: 'Сохранить / отправить файл',
            icon: const Icon(Icons.save_alt),
            onPressed: _save,
          ),
          IconButton(
            key: const Key('log-clear'),
            tooltip: 'Очистить',
            icon: const Icon(Icons.delete_outline),
            onPressed: () => setState(AppLog.clear),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          // v1.9.14: подсказка, где лежит актуальный файловый журнал
          if (AppLog.lastFilePath != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Text(
                  'файл: ${AppLog.lastFilePath} (обновляется автоматически)',
                  key: const Key('log-file-path'),
                  style: Theme.of(context).textTheme.bodySmall),
            ),
          Expanded(
            child: _lines.isEmpty
            ? const Center(
                child: Text('Журнал пуст', key: Key('log-empty')))
            : ListView.builder(
                controller: _scroll,
                padding: const EdgeInsets.all(12),
                itemCount: _lines.length,
                itemBuilder: (_, i) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 1),
                  child: SelectableText(
                    _lines[i],
                    style: const TextStyle(
                        fontFamily: 'monospace', fontSize: 11),
                  ),
                ),
              ),
          ),
        ]),
      ),
    );
  }
}
