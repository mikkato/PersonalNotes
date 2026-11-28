import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/styles/atom-one-light.dart';

import '../../db/dao.dart';
import '../../state/providers.dart';
import '../../sync/orchestrator.dart';
import '../widgets/tag_chips.dart';
import 'history_screen.dart';

/// Editor: re_editor + markdown highlight + preview toggle + save→debounce→
/// setNote+sync (design D5/§6). Internal links pn:// get highlight, tap opens.
class EditorScreen extends ConsumerStatefulWidget {
  final String noteId;
  const EditorScreen({super.key, required this.noteId});

  @override
  ConsumerState<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends ConsumerState<EditorScreen>
    with WidgetsBindingObserver {
  late final CodeLineEditingController _ctl;
  NoteRow? _row;
  bool _loading = true;
  bool _preview = false;
  bool _dirtyLocal = false;
  Timer? _debounce;
  // ref is unusable inside dispose() (Riverpod 2.6); capture it while alive
  SyncOrchestrator? _orch;

  @override
  void initState() {
    super.initState();
    _ctl = CodeLineEditingController();
    WidgetsBinding.instance.addObserver(this);
    _orch = ref.read(orchestratorProvider);
    _load();
  }

  Future<void> _load() async {
    final mk = ref.read(mkSessionProvider).mk;
    if (mk == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    final r = await (ref
            .read(databaseProvider)
            .select(ref.read(databaseProvider).items)
          ..where((t) => t.id.equals(widget.noteId)))
        .getSingleOrNull();
    NoteRow? row;
    if (r != null) {
      try {
        final res = core.unsealNote(r.id, mk, r.bodyEnvelopeB64);
        row = NoteRow(
          id: r.id,
          kind: r.kind,
          envelopeB64: r.bodyEnvelopeB64,
          openMeta: jsonDecode(r.openMeta) as Map,
          version: r.version,
          syncedVersion: r.syncedVersion,
          updatedAt: r.updatedAt,
          dirty: r.dirty,
          title: (res.meta['title'] as String?) ?? '',
          text: res.text,
          meta: res.meta,
        );
      } catch (_) {
        row = NoteRow(
          id: r.id, kind: r.kind, envelopeB64: r.bodyEnvelopeB64,
          openMeta: jsonDecode(r.openMeta) as Map, version: r.version,
          syncedVersion: r.syncedVersion, updatedAt: r.updatedAt,
          dirty: r.dirty, title: 'untitled', text: '', meta: const {});
      }
    }
    if (!mounted) return;
    setState(() {
      _row = row;
      _loading = false;
      _ctl.text = row?.text ?? '';
    });
    // Any controller change after the initial load is a local edit — typing
    // through CodeEditor AND programmatic edits (tests) mark the buffer dirty.
    _ctl.addListener(_markDirty);
  }

  void _markDirty() {
    if (_loading) return;
    _dirtyLocal = true;
  }

  void _onChanged(String _) {
    _dirtyLocal = true;
    _debounce?.cancel();
    // debounce 2s → save (design §6 editor / §4a sync trigger)
    _debounce = Timer(const Duration(seconds: 2), _save);
  }

  /// MAJOR-1: reads the controller text synchronously, then hands the
  /// drift-write to the orchestrator. Safe to call from dispose: everything
  /// we need is captured before the first await.
  void _flushSynced() {
    if (!_dirtyLocal || _row == null) return;
    _dirtyLocal = false;
    final text = _ctl.text;
    final meta = Map.of(_row!.meta);
    meta['title'] = !text.contains('\n') ? text : text.substring(0, text.indexOf('\n'));
    // fire-and-forget: the drift write completes even after the widget is gone
    _orch?.saveNote(widget.noteId, text, meta);
  }

  Future<void> _save() async {
    if (!_dirtyLocal || _row == null) return;
    _dirtyLocal = false;
    final text = _ctl.text;
    final meta = Map.of(_row!.meta);
    meta['title'] = !text.contains('\n') ? text : text.substring(0, text.indexOf('\n'));
    await ref.read(orchestratorProvider).saveNote(widget.noteId, text, meta);
    if (mounted) await ref.read(notesProvider.notifier).refresh();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // MAJOR-1: backgrounding must never lose edits (Android can kill us there)
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _debounce?.cancel();
      _flushSynced();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ctl.removeListener(_markDirty);
    _debounce?.cancel();
    // MAJOR-1: back-navigation < 2s after typing must still persist the text
    _flushSynced();
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final row = _row;
    final conflict = row != null &&
        (row.text.contains('<<<<<<< PersonalNotes local') ||
            row.meta['conflict'] != null);
    return Scaffold(
      appBar: AppBar(
        title: Text(row != null && row.title.isNotEmpty ? row.title : 'untitled'),
        actions: [
          IconButton(
            key: const Key('preview-toggle'),
            icon: Icon(_preview ? Icons.edit : Icons.visibility_outlined),
            onPressed: () => setState(() => _preview = !_preview),
          ),
          IconButton(
            icon: const Icon(Icons.history),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => HistoryScreen(noteId: widget.noteId))),
          ),
          IconButton(
            icon: const Icon(Icons.save_outlined),
            onPressed: () {
              _debounce?.cancel();
              _save();
            },
          ),
        ],
      ),
      body: Column(
        children: [
          ConflictBanner(hasConflict: conflict),
          Expanded(
            child: _preview
                ? SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: MarkdownBody(data: _ctl.text),
                  )
                : CodeEditor(
                    controller: _ctl,
                    onChanged: (_) => _onChanged(''),
                    readOnly: false,
                    wordWrap: false,
                    indicatorBuilder: (context, editingController,
                            chunkController, notifier) =>
                        Row(children: [
                      DefaultCodeLineNumber(
                        controller: editingController,
                        notifier: notifier,
                      ),
                      DefaultCodeChunkIndicator(
                          width: 20,
                          controller: chunkController,
                          notifier: notifier),
                    ]),
                    style: CodeEditorStyle(
                      fontSize: 15,
                      fontFamily: 'monospace',
                      codeTheme: CodeHighlightTheme(
                        languages: {
                          'markdown':
                              CodeHighlightThemeMode(mode: langMarkdown)
                        },
                        theme: atomOneLightTheme,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
