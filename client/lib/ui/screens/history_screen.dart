import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pncore/pncore.dart' as core;

import '../../state/providers.dart';
import '../../state/api_provider.dart';
import '../user_error.dart';
import '../../util/applog.dart';

/// History (design §6): revisions list from the API, line-diff vs current,
/// Revert → POST /revert (If-Match as PUT).
class HistoryScreen extends ConsumerStatefulWidget {
  final String noteId;
  const HistoryScreen({super.key, required this.noteId});

  @override
  ConsumerState<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends ConsumerState<HistoryScreen> {
  List<Map<String, dynamic>>? _revisions;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final revs = await ref.read(apiClientProvider).revisions(widget.noteId);
      if (mounted) setState(() => _revisions = revs);
    } catch (e) {
      AppLog.e('ui', 'history load failed: $e');
      if (mounted) setState(() => _error = userError(e));
    }
  }

  Future<void> _revert(int version) async {
    final row = await (ref
            .read(databaseProvider)
            .select(ref.read(databaseProvider).items)
          ..where((t) => t.id.equals(widget.noteId)))
        .getSingleOrNull();
    if (row == null) return;
    try {
      await ref
          .read(apiClientProvider)
          .revert(widget.noteId, version, row.syncedVersion);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Отменено')));
      ref.read(orchestratorProvider).syncNow();
      Navigator.pop(context);
    } catch (e) {
      AppLog.e('ui', 'revert failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(userError(e))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('История')),
      body: _error != null
          ? Center(child: Text(_error!))
          : _revisions == null
              ? const Center(child: CircularProgressIndicator())
              : _revisions!.isEmpty
                  ? const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.history, size: 48),
                          SizedBox(height: 12),
                          Text('Версий пока нет',
                              key: Key('history-empty'),
                              style: TextStyle(fontWeight: FontWeight.w600)),
                          SizedBox(height: 4),
                          Text('Изменения появятся после синхронизации',
                              style: TextStyle(fontSize: 13)),
                        ],
                      ),
                    )
                  : ListView.builder(
                  itemCount: _revisions!.length,
                  itemBuilder: (context, i) {
                    final rev = _revisions![i];
                    final lines = _lineDiffSummary(rev);
                    return ListTile(
                      title: Text('Версия ${rev['version']} — ${rev['createdAt']}'),
                      subtitle: lines.isEmpty ? null : Text(lines),
                      trailing: IconButton(
                        tooltip: 'Откатить к этой версии',
                        icon: const Icon(Icons.undo),
                        onPressed: () => _revert(rev['version'] as int),
                      ),
                    );
                  },
                ),
    );
  }

  String _lineDiffSummary(Map<String, dynamic> rev) {
    final mk = ref.read(mkSessionProvider).mk;
    if (mk == null) return '';
    try {
      final old = core.unsealNote(widget.noteId, mk, rev['body'] as String);
      final cur = currentText(ref, widget.noteId);
      if (cur == null) return '';
      return diffLines(old.text, cur);
    } catch (_) {
      return '';
    }
  }
}

String? currentText(WidgetRef ref, String id) {
  for (final n in ref.read(notesProvider).notes) {
    if (n.id == id) return n.text;
  }
  return null;
}

/// Own line-diff (design §6 history): simple LCS-free diff via set ops +
/// counts (highlight of changed lines is enough for the revision view).
String diffLines(String a, String b) {
  final al = a.split('\n'), bl = b.split('\n');
  final as = al.toSet(), bs = bl.toSet();
  final removed = al.where((l) => !bs.contains(l)).length;
  final added = bl.where((l) => !as.contains(l)).length;
  if (removed == 0 && added == 0) return 'без изменений';
  return '+$added / −$removed строк';
}
