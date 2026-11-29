import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/styles/atom-one-dark.dart';
import 'package:re_highlight/styles/atom-one-light.dart';

import '../../db/dao.dart';
import '../../state/providers.dart';
import '../../sync/orchestrator.dart';
import '../../strings.dart';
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
          dirty: r.dirty, title: kUntitled, text: '', meta: const {});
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
    // MAJOR (UX-6): highlight theme follows brightness — atomOneLight on a
    // dark canvas was unreadable; re_highlight ships both styles.
    final dark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final conflict = row != null &&
        (row.text.contains('<<<<<<< PersonalNotes local') ||
            row.meta['conflict'] != null);
    // brief §2.5: back in editor = save + pop immediately (local persist is
    // instant, outbox push rides in background — never block on «сохраняем»).
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _debounce?.cancel();
          _flushSynced();
        }
      },
      child: Scaffold(
        // brief §2.6: default true — editor stretches when IME opens
        resizeToAvoidBottomInset: true,
        restorationId: 'editor/${widget.noteId}', // draft restore id (§5.3)
        appBar: AppBar(
          title: Text(row != null && row.title.isNotEmpty
              ? row.title
              : 'Без названия'),
          actions: [
            IconButton(
              key: const Key('preview-toggle'),
              tooltip: 'Предпросмотр',
              icon: Icon(_preview ? Icons.edit : Icons.visibility_outlined),
              onPressed: () => setState(() => _preview = !_preview),
            ),
            IconButton(
              tooltip: 'История',
              icon: const Icon(Icons.history),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => HistoryScreen(noteId: widget.noteId))),
            ),
            IconButton(
              tooltip: 'Сохранить',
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
                      restorationId: 'editorPreview/${widget.noteId}',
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
                        textColor: cs.onSurface,
                        cursorColor: cs.primary,
                        backgroundColor: cs.surface,
                        codeTheme: CodeHighlightTheme(
                          languages: {
                            'markdown':
                                CodeHighlightThemeMode(mode: langMarkdown)
                          },
                          theme: dark ? atomOneDarkTheme : atomOneLightTheme,
                        ),
                      ),
                    ),
            ),
            // brief §2.6 FROZEN: markdown toolbar rides above the IME via
            // AnimatedPadding(viewInsets.bottom), 48dp row of 40dp icons.
            _MarkdownToolbar(
              onWrap: (mark) => _applyMark(mark),
              onList: () => _insertPrefix('- '),
              onCheck: () => _insertPrefix('- [ ] '),
            ),
          ],
        ),
      ),
    );
  }

  /// B/I-style wrap of selection (or insert markers at caret) in re_editor.
  void _applyMark(String mark) {
    final sel = _ctl.selectedText;
    _ctl.replaceSelection('$mark$sel$mark');
    _onChanged('');
  }

  void _insertPrefix(String prefix) {
    _ctl.replaceSelection('\n$prefix');
    _onChanged('');
  }
}

/// Horizontal markdown toolbar pinned above the keyboard (brief §2.6):
/// AnimatedPadding on MediaQuery.viewInsets.bottom, 150ms, 48dp row.
class _MarkdownToolbar extends StatelessWidget {
  final void Function(String mark) onWrap;
  final VoidCallback onList;
  final VoidCallback onCheck;
  const _MarkdownToolbar({
    required this.onWrap,
    required this.onList,
    required this.onCheck,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
      color: cs.surfaceContainerHigh,
      child: Padding(
        // brief §2.7: custom bottom elements eat viewPadding too (nav bar)
        padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom +
                MediaQuery.viewPaddingOf(context).bottom),
        child: SizedBox(
          height: 48,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: [
                _btn(Icons.format_bold, 'Жирный', () => onWrap('**'), cs),
                _btn(Icons.format_italic, 'Курсив', () => onWrap('*'), cs),
                _btn(Icons.title, 'Заголовок', () => onWrap('# '), cs),
                _btn(Icons.code, 'Код', () => onWrap('`'), cs),
                _btn(Icons.link, 'Ссылка', () => onWrap('[]()'), cs),
                _btn(Icons.format_list_bulleted, 'Список', onList, cs),
                _btn(Icons.checklist, 'Чек-лист', onCheck, cs),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _btn(IconData icon, String tip, VoidCallback onTap, ColorScheme cs) {
    return IconButton(
      icon: Icon(icon, size: 24, color: cs.onSurfaceVariant),
      tooltip: tip,
      // 48dp hit target (M3 §4.1); IconButton M3 default
      onPressed: () {
        HapticFeedback.selectionClick();
        onTap();
      },
    );
  }
}
