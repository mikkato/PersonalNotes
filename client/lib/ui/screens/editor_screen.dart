import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/re_highlight.dart' show Mode;
import 'package:re_highlight/styles/atom-one-dark.dart';
import 'package:re_highlight/styles/atom-one-light.dart';

import '../../db/dao.dart';
import '../../llm/llm_settings.dart';
import '../widgets/note_tags_editor.dart';
import '../../speech/stt.dart';
import '../../state/providers.dart';
import '../../sync/orchestrator.dart';
import '../../strings.dart';
import '../../util/applog.dart';
import '../../util/note_format.dart';
import '../widgets/tag_chips.dart';
import '../llm_actions.dart';
import '../snack.dart';

/// v1.4.1: язык заметки = правила markdown + ЖИРНАЯ первая строка (название
/// заметки до первого перевода строки). Реализовано языковым режимом
/// re_highlight: match с lookbehind `(?<!\n)^` срабатывает только на первой
/// строке; тема 'strong' (bold) уже есть в atom-one-стилях.
Mode _pnNoteLang() => Mode(
      name: 'pn-note',
      disableAutodetect: true,
      refs: langMarkdown.refs,
      contains: [
        Mode(className: 'strong', match: r'(?<!\n)^[^\n]*'),
        ...?langMarkdown.contains,
      ],
    );

/// Editor: re_editor + markdown highlight + preview toggle + save→debounce→
/// setNote+sync (design D5/§6). Internal links pn:// get highlight, tap opens.
class EditorScreen extends ConsumerStatefulWidget {
  final String noteId;
  /// v1.4: false (default) = open in read mode; true = straight to the editor
  /// (e.g. pencil tap from the list).
  final bool startEditing;
  const EditorScreen({super.key, required this.noteId, this.startEditing = false});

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
  // v1.4: просмотр vs редактирование. Открытие заметки = просмотр (карандаш
  // включает правку); пустая/новая заметка сразу в редакторе.
  bool _editing = false;
  Timer? _debounce;
  // ref is unusable inside dispose() (Riverpod 2.6); capture it while alive
  SyncOrchestrator? _orch;

  @override
  void initState() {
    super.initState();
    _ctl = CodeLineEditingController();
    WidgetsBinding.instance.addObserver(this);
    _orch = ref.read(orchestratorProvider);
    _sttService = ref.read(speechServiceProvider);
    _load();
    _initStt();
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
        // v1.7: нечитаемый конверт открываем read-only с баннером — слепая
        // правка и перезапечат удаляются (см. orchestrator.saveNote гейт).
        row = NoteRow(
          id: r.id, kind: r.kind, envelopeB64: r.bodyEnvelopeB64,
          openMeta: jsonDecode(r.openMeta) as Map, version: r.version,
          syncedVersion: r.syncedVersion, updatedAt: r.updatedAt,
          dirty: r.dirty, title: kUntitled, text: '', meta: const {},
          undecryptable: true);
      }
    }
    if (!mounted) return;
    setState(() {
      _row = row;
      _loading = false;
      _ctl.text = row?.text ?? '';
      // пустая (в т.ч. только что созданная) — сразу редактор; с текстом — просмотр
      _editing = widget.startEditing ||
          ((row?.text ?? '').isEmpty && row?.undecryptable != true);
    });
    // Any controller change after the initial load is a local edit — typing
    // through CodeEditor AND programmatic edits (tests) mark the buffer dirty.
    _ctl.addListener(_markDirty);
  }

  void _markDirty() {
    if (_loading) return;
    _dirtyLocal = true;
    saveHint.value = 'Не сохранено';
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
    // v1.7: saveNote бросает StateError('undecryptable') — молча гасим (write
    // уже запрещён на уровне оркестратора, бэкап-данные целы).
    _orch?.saveNote(widget.noteId, text, meta)?.catchError((_) {});
  }

  Future<void> _save() async {
    if (!_dirtyLocal || _row == null) return;
    _dirtyLocal = false;
    final text = _ctl.text;
    final meta = Map.of(_row!.meta);
    meta['title'] = !text.contains('\n') ? text : text.substring(0, text.indexOf('\n'));
    try {
      await ref.read(orchestratorProvider).saveNote(widget.noteId, text, meta);
    } on StateError catch (e) {
      if (e.message != 'undecryptable') rethrow;
      if (mounted) {
        ScaffoldMessenger.of(context).showPnSnack(const SnackBar(
            key: Key('save-refused-snackbar'),
            content: Text(
                'Заметка не открывается текущим ключом — изменение отклонено, '
                'данные не перезаписаны')));
      }
      return;
    }
    if (mounted) {
      _hintSaved();
      await ref.read(notesProvider.notifier).refresh();
    }
  }

  /// v1.9.25: назначение/снятие тегов — мета заметки перезаписывается сразу
  /// (не через debounce буфера): saveNote принимает текущий текст + новые
  /// meta, sync уходит фоном.
  Future<void> _setTags(List<String> tags) async {
    final row = _row;
    if (row == null || row.undecryptable) return;
    final meta = Map.of(row.meta)..['tags'] = tags;
    try {
      await ref
          .read(orchestratorProvider)
          .saveNote(widget.noteId, _ctl.text, meta);
      if (!mounted) return;
      setState(() => _row = row.copyWith(meta: meta));
      await ref.read(notesProvider.notifier).refresh();
    } on StateError catch (e) {
      if (e.message != 'undecryptable') rethrow;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // MAJOR-1: backgrounding must never lose edits (Android can kill us there)
    // v2.0.5: hidden/detached — тоже точки сброса: при удалении задачи из
    // recents на Android процесс может быть убит без полного прохода
    // paused, но hidden/detached приходят хотя бы перед смертью; любой
    // «остывающий» состояние обязан сохранить буфер.
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _debounce?.cancel();
      _flushSynced();
    }
  }

  @override
  void dispose() {
    saveHint.dispose();
    _saveHintTimer?.cancel();
    _sttAmpTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _ctl.removeListener(_markDirty);
    _debounce?.cancel();
    // запись не должна пережить экран (нативный трекер живёт в Activity)
    _disposeStt();
    // MAJOR-1: back-navigation < 2s after typing must still persist the text
    _flushSynced();
    _ctl.dispose();
    super.dispose();
  }

  void _disposeStt() {
    final svc = _sttService;
    if (svc == null) return;
    if (_sttRecording) {
      // ref мёртв в dispose — только прямой вызов канала без ref
      svc.recordCancel().catchError((_) {});
    }
    _sttRecording = false;
  }

  @override
  Widget build(BuildContext context) {
    // смена модели/тумблера в настройках — переподключаемся на лету:
    // активный STT всегда ровно один, прежний освобождается нативным слоем
    ref.listen(sttSettingsProvider, (prev, next) {
      if (prev?.modelId != next.modelId || prev?.enabled != next.enabled) {
        _initStt();
      }
    });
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
              // v1.7.7: markdown-разметку в заголовке не показываем
              ? plainPreview(row.title).trim()
              : 'Без названия',
              // M6: длинный заголовок не должен упираться в actions
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
          actions: [
            if (!_editing) ...[
              // v1.4 просмотр: карандаш включает правку, копирование — в буфер
              IconButton(
                key: const Key('note-edit'),
                tooltip: 'Редактировать',
                icon: const Icon(Icons.edit_outlined),
                // v1.7: нечитаемую заметку редактировать нельзя (риск затирания)
                onPressed: row != null && row.undecryptable
                    ? null
                    : () => setState(() => _editing = true),
              ),
              IconButton(
                key: const Key('note-copy'),
                tooltip: 'Скопировать',
                icon: const Icon(Icons.copy_outlined),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: _ctl.text));
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showPnSnack(
                      const SnackBar(content: Text('Скопировано')));
                },
              ),
            ] else ...[
              IconButton(
                key: const Key('preview-toggle'),
                tooltip: 'Предпросмотр',
                icon: Icon(_preview ? Icons.edit : Icons.visibility_outlined),
                onPressed: () => setState(() => _preview = !_preview),
              ),
              // v1.7.3: ИИ-ассистент — только когда настроен и заметка читаема
              if (ref.watch(llmClientProvider) != null &&
                  row?.undecryptable != true)
                IconButton(
                  key: const Key('note-llm'),
                  tooltip: 'ИИ: структурировать',
                  icon: const Icon(Icons.auto_awesome_outlined),
                  onPressed: _llmBusy
                      ? null
                      : () => _runLlm(),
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
          ],
        ),
        body: Column(
          children: [
            ConflictBanner(hasConflict: conflict),
            if (row != null && row.undecryptable)
              Material(
                key: const Key('undecryptable-banner'),
                color: cs.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    children: [
                      Icon(Icons.lock_outline,
                          size: 18, color: cs.onErrorContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Заметка не открывается текущим ключом. Правка '
                          'заблокирована, чтобы не перезаписать данные.',
                          style: TextStyle(
                              fontSize: 13, color: cs.onErrorContainer),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            // v1.9.25: теги заметки — прямо в редакторе (чипы + добавление)
            if (row != null && !row.undecryptable)
              NoteTagsEditor(
                noteId: widget.noteId,
                tags: row.tags,
                onChanged: _setTags,
              ),
            Expanded(
              child: Stack(
                children: [
                  (!_editing || _preview)
                      ? SelectionArea(
                          // v1.6.1: в просмотре заметка рендерится как markdown и
                          // текст выделяется жестом/долгим тапом — контекстное
                          // меню Flutter даёт «Копировать» для выделенного фрагмента.
                          key: const Key('note-view-select'),
                          child: SingleChildScrollView(
                            key: const Key('note-view'),
                            restorationId: 'editorPreview/${widget.noteId}',
                            padding: const EdgeInsets.all(16),
                            child: MarkdownBody(
                                data: _ctl.text, selectable: true),
                          ),
                        )
                      : CodeEditor(
                          controller: _ctl,
                          onChanged: (_) => _onChanged(''),
                          readOnly: false,
                          // v2.0.5: автоперенос строки по границе экрана —
                          // заметки читаются без горизонтального скролла.
                          // Номера строк (DefaultCodeLineNumber) остаются:
                          // индикатор в Row слева и не зависит от wordWrap.
                          wordWrap: true,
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
                                'pn-note': CodeHighlightThemeMode(
                                    mode: _pnNoteLang())
                              },
                              theme:
                                  dark ? atomOneDarkTheme : atomOneLightTheme,
                            ),
                          ),
                        ),
                  // v1.9.8: плавающая PTT-кнопка — справа внизу НАД полем
                  // редактора, появляется только когда диктовка активна
                  // (включена + модель установлена) и идёт правка.
                  if (_sttAvailable && _editing && !_preview)
                    Positioned(
                      right: 12,
                      bottom: 12,
                      child: _PttButton(
                        recording: _sttRecording,
                        busy: _sttBusy,
                        amplitude: _sttAmp,
                        onPressStart: _sttPressStart,
                        onPressEnd: _sttPressEnd,
                      ),
                    ),
                ],
              ),
            ),
            // v1.7.7: строка статуса заметки — размер/строки/символы +
            // определённый по содержанию формат (plain / markdown).
            // В режиме редактирования считается по буферу (живой пересчёт
            // на каждое изменение), в просмотре — по строке row.
            _NoteStatusBar(
                key: const Key('note-stats-bar'),
                controller: _ctl,
                saveHint: saveHint,
                editable: _editing && !_preview),
            // brief §2.6 FROZEN: markdown toolbar rides above the IME via
            // AnimatedPadding(viewInsets.bottom), 48dp row of 40dp icons.
            // v1.4: toolbar only in the editing mode (view = clean screen).
            if (_editing && !_preview) ...[
              _MarkdownToolbar(
                onWrap: (mark) => _applyMark(mark),
                onHeading: _heading,
                onLink: _link,
                onList: () => _insertPrefix('- '),
                onCheck: () => _insertPrefix('- [ ] '),
                onPaste: _pasteClipboard,
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// v1.7.2: re_editor 0.10 не рисует мобильный тулбар выделения, поэтому
  /// «Вставить» живёт в тулбаре: буфер → вставка на место каретки (поверх
  /// выделения), с отметкой dirty и дебаунс-сейвом как при обычном вводе.
  Future<void> _pasteClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showPnSnack(
            const SnackBar(content: Text('Буфер обмена пуст')));
      }
      return;
    }
    if (!mounted) return;
    _ctl.replaceSelection(text);
    _onChanged('');
    setState(() {}); // тулбар/подсветка обновятся сами, каретка — нет
  }

  bool _llmBusy = false;

  // ---------- v1.9.7: диктовка (push-to-talk, локальный STT) ----------

  /// доступна ли диктовка: тумблер в настройках + Android + установленная модель
  bool _sttAvailable = false;
  String? _sttModelId;
  SpeechService? _sttService;

  /// идёт запись / идёт расшифровка
  bool _sttRecording = false;
  bool _sttBusy = false;
  double _sttAmp = 0;
  Timer? _sttAmpTimer;
  static const _dictationHint =
      'Держите кнопку микрофона и говорите — отпустите, чтобы вставить текст';

  /// состояние для тулбара: есть ли установленная модель
  Future<void> _initStt() async {
    final notifier = ref.read(sttSettingsProvider.notifier);
    await notifier.loaded;
    if (!ref.read(sttSettingsProvider).enabled) {
      if (mounted && (_sttAvailable || _sttModelId != null)) {
        setState(() {
          _sttAvailable = false;
          _sttModelId = null;
        });
      }
      return;
    }
    final id = await selectedInstalledModel(
        _sttService!, ref.read(sttSettingsProvider).modelId);
    if (id == null || !mounted) return;
    // смена модели: активным может быть только один STT — нативный слой
    // при transcribe освободит прежний движок и загрузит новый; модель с
    // диска не удаляется и остаётся доступной для обратного выбора
    setState(() {
      _sttAvailable = true;
      _sttModelId = id;
    });
  }

  void _snack(String text) {
    if (!mounted) return;
    final m = ScaffoldMessenger.of(context);
    m.clearSnackBars();
    m.showPnSnack(SnackBar(
        key: const Key('stt-hint-snackbar'),
        content: Text(text),
        duration: const Duration(seconds: 3)));
  }

  Future<void> _sttPressStart() async {
    if (_sttRecording || _sttBusy) return;
    try {
      await ref.read(speechServiceProvider).recordStart();
    } catch (e) {
      _snack('Микрофон не открылся: $e');
      return;
    }
    HapticFeedback.lightImpact();
    setState(() => _sttRecording = true);
    _sttAmpTimer = Timer.periodic(const Duration(milliseconds: 120), (t) async {
      if (!mounted || !_sttRecording) {
        t.cancel();
        return;
      }
      try {
        final a = await ref.read(speechServiceProvider).amplitude();
        if (mounted) setState(() => _sttAmp = a);
      } catch (_) {
        t.cancel();
      }
    });
  }

  Future<void> _sttPressEnd() async {
    if (!_sttRecording) return;
    _sttAmpTimer?.cancel();
    HapticFeedback.lightImpact();
    setState(() {
      _sttRecording = false;
      _sttAmp = 0;
      _sttBusy = true;
    });
    String? inserted;
    String? error;
    String? correctionWarning;
    try {
      final stop = await ref.read(speechServiceProvider).recordStop();
      if (stop == null) {
        error = 'Слишком коротко — скажите подлиннее';
      } else {
        final id = _sttModelId;
        if (id == null) throw StateError('модель не выбрана');
        var text = await ref
            .read(speechServiceProvider)
            .transcribe(stop['path'] as String, id);
        // LLM-коррекция ошибок распознавания (если включена и ИИ настроен)
        final stt = ref.read(sttSettingsProvider);
        final llm = ref.read(llmSettingsProvider);
        if (stt.correctWithLlm && llm.configured && text.trim().isNotEmpty) {
          final apiKey = await ref.read(llmSettingsProvider.notifier).apiKey();
          if (apiKey != null && apiKey.isNotEmpty) {
            final c = await correctDictation(
                llm.baseUrl, apiKey, llm.model, text);
            text = c.text;
            if (c.warning != null) correctionWarning = c.warning;
          }
        }
        if (text.trim().isEmpty) {
          error = 'Речь не распознана';
        } else {
          inserted = text.trim();
        }
      }
    } catch (e) {
      AppLog.e('stt', 'dictation failed: $e');
      // нативная причина обязательна: без неё «Распознавание не удалось»
      // нечем диагностировать (transcribe падает и на missing file, и на
      // released recognizer, и на битой модели)
      if (e is PlatformException) {
        error = 'Распознавание не удалось: ${e.message ?? e.code}';
      } else {
        error = e is StateError
            ? e.message
            : 'Распознавание не удалось: ${e.toString()}';
      }
    } finally {
      if (mounted) setState(() => _sttBusy = false);
    }
    if (error != null) {
      _snack(error);
      return;
    }
    if (inserted == null || !mounted) return;
    // КАЖДЫЙ сеанс диктовки вставляется отдельной строкой (требование
    // пользователя). Каретка задаёт место вставки; переводы строки
    // добавляются только там, где их не хватает, а каретка уходит в
    // конец блока — следующий сеанс откроет ещё одну новую строку.
    final ctl = _ctl;
    final current = ctl.text;
    final caret = ctl.selection.end.offset.clamp(0, current.length);
    final before = current.substring(0, caret);
    final after = current.substring(caret);
    final lead = (before.isEmpty || before.endsWith('\n')) ? '' : '\n';
    final trail = (after.isEmpty || after.startsWith('\n')) ? '' : '\n';
    ctl.text = '$before$lead$inserted$trail$after';
    final caretNew = before.length + lead.length + inserted.length;
    ctl.selection = ctl.selection.copyWith(
        baseOffset: caretNew, extentOffset: caretNew);
    _onChanged('');
    _snack(correctionWarning ?? 'Диктовка вставлена');
  }

  void _sttCancel() {
    if (_sttRecording) {
      _sttAmpTimer?.cancel();
      unawaited(ref.read(speechServiceProvider).recordCancel()
          .catchError((_) {}));
    }
    _sttRecording = false;
    _sttAmp = 0;
  }

  /// v1.7.3: ИИ-ассистент. Снимок текста до запроса; если за время запроса
  /// пользователь что-то напечатал — предложение не подменяет ввод, а
  /// предлагается как дополнение внизу. Применение идёт через обычный путь
  /// контроллера → дебаунс → orchestrator.saveNote (гейт undecryptable и
  /// история версий работают как для любой правки).
  Future<void> _runLlm() async {
    _debounce?.cancel();
    _flushSynced();
    final snapshot = _ctl.text;
    setState(() => _llmBusy = true);
    String? result;
    try {
      result = await runLlmAssistant(context, ref, snapshot);
    } finally {
      if (mounted) setState(() => _llmBusy = false);
    }
    if (result == null || !mounted) return;
    final current = _ctl.text;
    if (current != snapshot) {
      // текст менялся, пока модель думала — не затираем, дописываем
      final tail = current.endsWith('\n') ? '' : '\n';
      _ctl.text = '$current$tail\n$result\n';
    } else {
      _ctl.text = result;
    }
    _onChanged('');
    final m = ScaffoldMessenger.of(context);
    m.clearSnackBars();
    m.showPnSnack(const SnackBar(
        content: Text('Применено — при необходимости отредактируйте вручную')));
    Timer(const Duration(milliseconds: 2100), () {
      try {
        m.hideCurrentSnackBar();
      } catch (_) {}
    });
    setState(() {});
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

  /// UI/UX Pro Max рой I2: «Заголовок» — префикс строки, а не wrap-мусор
  /// («#текст# » от старой механики). Вставляется в начало текущей строки.
  void _heading() {
    final line = _ctl.selection.baseIndex;
    _ctl.replaceSelection(
        '# ', CodeLineSelection.collapsed(index: line, offset: 0));
    _onChanged('');
  }

  /// I2: «Ссылка» — [выделенное]() либо []() с кареткой между [].
  void _link() {
    final sel = _ctl.selection;
    final text = _ctl.selectedText;
    if (text.isNotEmpty) {
      _ctl.replaceSelection('[$text]()');
      if (sel.baseIndex == sel.extentIndex) {
        _ctl.selection = CodeLineSelection.collapsed(
            index: sel.baseIndex, offset: sel.baseOffset + text.length + 3);
      }
    } else {
      _ctl.replaceSelection('[]()');
      if (sel.baseIndex == sel.extentIndex) {
        _ctl.selection = CodeLineSelection.collapsed(
            index: sel.baseIndex, offset: sel.baseOffset + 3);
      }
    }
    _onChanged('');
  }

  /// UI/UX Pro Max рой I3: видимый исход сохранения (иначе пользователь не
  /// отличает буфер в дебаунсе от сохранённого).
  final ValueNotifier<String?> saveHint = ValueNotifier<String?>(null);
  Timer? _saveHintTimer;

  void _hintSaved() {
    _saveHintTimer?.cancel();
    saveHint.value = 'Сохранено';
    _saveHintTimer = Timer(const Duration(milliseconds: 1500), () {
      if (saveHint.value == 'Сохранено') saveHint.value = null;
    });
  }
}

/// v1.7.7: нижняя строка статуса заметки (просмотр и редактирование):
/// размер, строки, символы и определённый по содержанию формат. Считается
/// по буферу контроллера — в режиме правки пересчёт на каждое изменение
/// идёт через AnimatedBuilder, без пересборки всего редактора.
class _NoteStatusBar extends StatelessWidget {
  final CodeLineEditingController controller;
  final bool editable;
  final ValueNotifier<String?>? saveHint;
  const _NoteStatusBar({
    super.key,
    required this.controller,
    required this.editable,
    this.saveHint,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    Widget frame(String t) {
      final s = NoteStats.of(t);
      final m = looksLikeMarkdown(t);
      return Material(
        color: cs.surfaceContainerHigh,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            child: Row(
              children: [
                Icon(m ? Icons.article_outlined : Icons.notes_outlined,
                    size: 14, color: cs.onSurfaceVariant),
                const SizedBox(width: 6),
                Text(m ? 'Markdown' : 'Обычный текст',
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant)),
                Expanded(
                  child: ValueListenableBuilder<String?>(
                    valueListenable:
                        saveHint ?? ValueNotifier<String?>(null),
                    builder: (context, hint, _) => Text(
                      // I3: исход сохранения; M7: единицы у чисел
                      hint ??
                          (editable
                              ? '${s.humanBytesShort} · ${s.lines} '
                                  '${pluralRu(s.lines, "строка", "строки", "строк")} · '
                                  '${s.chars} симв.'
                              : s.label),
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // просмотр: строка статична; правка: пересчёт на каждое изменение
    // контроллера (AnimatedBuilder не пересобирает CodeEditor)
    if (!editable) return frame(controller.text);
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) => frame(controller.text),
    );
  }
}

/// Horizontal markdown toolbar pinned above the keyboard (brief §2.6):
/// AnimatedPadding on MediaQuery.viewInsets.bottom, 150ms, 48dp row.
class _MarkdownToolbar extends StatelessWidget {
  final void Function(String mark) onWrap;
  final VoidCallback onHeading;
  final VoidCallback onLink;
  final VoidCallback onList;
  final VoidCallback onCheck;
  final VoidCallback? onPaste;
  const _MarkdownToolbar({
    required this.onWrap,
    required this.onHeading,
    required this.onLink,
    required this.onList,
    required this.onCheck,
    this.onPaste,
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
        // UI/UX Pro Max рой I1: Scaffold уже поднимает body над IME
        // (resizeToAvoidBottomInset: true) — тулбар внутри body не должен
        // съедать viewInsets ещё раз (двойной зазор/переполнение)
        padding: EdgeInsets.only(
            bottom: MediaQuery.viewPaddingOf(context).bottom),
        child: SizedBox(
          height: 48,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: [
                _btn(Icons.format_bold, 'Жирный', () => onWrap('**'), cs),
                _btn(Icons.format_italic, 'Курсив', () => onWrap('*'), cs),
                _btn(Icons.title, 'Заголовок', onHeading, cs),
                _btn(Icons.code, 'Код', () => onWrap('`'), cs),
                _btn(Icons.link, 'Ссылка', onLink, cs),
                _btn(Icons.format_list_bulleted, 'Список', onList, cs),
                _btn(Icons.checklist, 'Чек-лист', onCheck, cs),
                if (onPaste != null)
                  _btn(Icons.content_paste, 'Вставить', onPaste!, cs),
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

/// v1.9.8: плавающая PTT-кнопка над полем редактора (справа внизу).
/// Держать — запись, отпустить — расшифровка и вставка (механика hold из
/// Fieldpilot). Пульсирует по громкости; короткий тап — подсказка.
class _PttButton extends StatefulWidget {
  final bool recording;
  final bool busy;
  final double amplitude;
  final Future<void> Function() onPressStart;
  final Future<void> Function() onPressEnd;
  const _PttButton({
    this.recording = false,
    this.busy = false,
    required this.amplitude,
    required this.onPressStart,
    required this.onPressEnd,
  });

  @override
  State<_PttButton> createState() => _PttButtonState();
}

class _PttButtonState extends State<_PttButton> {
  bool _held = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // amplitude -> визуальный радиус пульсации
    final scale = 1.0 + (widget.amplitude.clamp(0.0, 1.0)) * 0.35;
    return Semantics(
      button: true,
      label: 'Диктовка',
      child: GestureDetector(
        key: const Key('stt-mic'),
        onLongPressStart: (_) {
          _held = true;
          setState(() {});
          widget.onPressStart();
        },
        onLongPressEnd: (_) {
          if (!_held) return;
          _held = false;
          widget.onPressEnd();
          setState(() {});
        },
        // короткий тап — старт+стоп (даёт «слишком коротко») либо подсказка
        onTap: widget.recording || widget.busy
            ? null
            : () async {
                await widget.onPressStart();
                await widget.onPressEnd();
              },
        child: AnimatedScale(
          duration: const Duration(milliseconds: 120),
          scale: _held ? scale : 1.0,
          child: Material(
            elevation: 3,
            shape: const CircleBorder(),
            color: _held ? cs.error : cs.primaryContainer,
            child: SizedBox(
              width: 56,
              height: 56,
              child: Center(
                child: widget.busy
                    ? SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(
                            strokeWidth: 2.5,
                            color: cs.onPrimaryContainer))
                    : Icon(
                        _held ? Icons.mic : Icons.mic_none,
                        color: _held ? cs.onError : cs.onPrimaryContainer,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
