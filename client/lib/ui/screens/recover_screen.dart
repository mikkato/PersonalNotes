import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../crypto/kit.dart';

/// Default picker: SAF-backed on Android, no typed paths (MAJOR UX-2).
Future<PlatformFile?> defaultPickKitFile() async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['pnkit'],
    withData: true, // bytes straight into restoreMkFromFile
  );
  return (result == null || result.files.isEmpty) ? null : result.files.single;
}

/// Zero-knowledge password recovery (RECOVERY_KIT_DESIGN D4/D6).
///
/// email → `.pnkit` file (system picker, bytes in memory) → radio «слова |
/// коды» → 32-word field OR 4..12 code fields (case/dash normalization +
/// index dedup live inside pncore's decoder) → new password (same ≥12 rule
/// as RegisterIn) → POST /api/auth/recovery-reset with keycheck recomputed
/// from the opened MK.
/// All failures collapse into the single text «не удалось восстановить:
/// проверьте файл и коды» (no oracle). Success: MK goes to [onMkRestored]
/// (MkSession) and the caller routes the user to the login screen.
class RecoverScreen extends StatefulWidget {
  final Future<Uint8List> Function(
      Uint8List fileBytes, String email, List<String> words, List<String> codes)
      restore;
  final Future<void> Function(String email, String keycheckHex, String password)
      reset;
  final void Function(Uint8List mk) onMkRestored;
  final void Function() onDone;
  /// Injectable for tests; defaults to the platform file picker.
  final Future<PlatformFile?> Function() pickFile;
  /// Pre-fill email when known (login/unlock callers).
  final String initialEmail;

  const RecoverScreen({
    super.key,
    required this.restore,
    required this.reset,
    required this.onMkRestored,
    required this.onDone,
    this.pickFile = defaultPickKitFile,
    this.initialEmail = '',
  });

  @override
  State<RecoverScreen> createState() => _RecoverScreenState();
}

class _RecoverScreenState extends State<RecoverScreen> {
  late final TextEditingController _email =
      TextEditingController(text: widget.initialEmail);
  final _words = TextEditingController();
  final _codes = [
    for (var i = 0; i < 4; i++) TextEditingController(),
  ];
  final _password = TextEditingController();
  PlatformFile? _kitFile;
  bool _byWords = false;
  bool _busy = false;
  String? _error;
  bool _done = false;

  static final _emailRe = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');

  @override
  void dispose() {
    _email.dispose();
    _words.dispose();
    for (final c in _codes) {
      c.dispose();
    }
    _password.dispose();
    super.dispose();
  }

  Future<void> _pickFile() async {
    try {
      final f = await widget.pickFile();
      if (f != null && mounted) setState(() => _kitFile = f);
    } catch (_) {
      if (mounted) setState(() => _error = 'Не удалось открыть файл');
    }
  }

  /// Local validation only (fields); crypto/server failures get the single
  /// opaque text. Returns null when ok.
  String? _validate() {
    final email = _email.text.trim();
    if (!_emailRe.hasMatch(email)) return 'Укажите корректный email';
    if (_kitFile?.bytes == null) return 'Выберите файл .pnkit';
    if (_byWords) {
      final n = _words.text.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).length;
      if (n != 32) return 'Нужно ровно 32 слова (есть: $n)';
    } else {
      final given = _codes.map((c) => c.text.trim()).where((t) => t.isNotEmpty);
      if (given.length < 4) return 'Нужно минимум 4 кода';
    }
    if (_password.text.length < 12) {
      return 'Пароль: минимум 12 символов';
    }
    return null;
  }

  Future<void> _submit() async {
    final bad = _validate();
    if (bad != null) {
      setState(() => _error = bad);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final fileBytes = _kitFile!.bytes!;
      final email = _email.text.trim().toLowerCase();
      final words = _byWords
          ? _words.text.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList()
          : null;
      final codes = _byWords
          ? null
          : _codes.map((c) => c.text).where((t) => t.trim().isNotEmpty).toList();
      final mk = await widget.restore(
          fileBytes, email, words ?? const [], codes ?? const []);
      await widget.reset(email, hex(kitKeycheckOf(mk, email)), _password.text);
      widget.onMkRestored(mk);
      if (!mounted) return;
      setState(() => _done = true);
    } on StateError catch (e) {
      // 429 keeps its own text (actionable); 403/unknown collapse into the
      // single no-oracle formulation (D6).
      if (mounted) {
        setState(() => _error = e.message == 'too many requests'
            ? 'Слишком много попыток — попробуйте через час'
            : kitRestoreError);
      }
    } catch (_) {
      // local crypto failure (bad file/codes/words) — one formulation, D6.
      if (mounted) setState(() => _error = kitRestoreError);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_done) {
      // D4: sessions are revoked server-side; user signs in with the NEW pw.
      return Scaffold(
        appBar: AppBar(title: const Text('Восстановление')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Text(
                  'Доступ восстановлен, старые сессии отозваны.',
                  key: Key('recover-done'),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                FilledButton(
                  key: const Key('recover-to-login'),
                  onPressed: widget.onDone,
                  child: const Text('Перейти ко входу'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Восстановление')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextField(
              key: const Key('recover-email'),
              controller: _email,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(labelText: 'Email'),
            ),
            const SizedBox(height: 12),
            // MAJOR (UX-2): system file picker — typed paths are unusable
            // under Android scoped storage; bytes feed restoreMkFromFile.
            OutlinedButton.icon(
              key: const Key('recover-file'),
              onPressed: _busy ? null : _pickFile,
              icon: const Icon(Icons.folder_open),
              label: Text(_kitFile == null
                  ? 'Выбрать файл .pnkit'
                  : _kitFile!.name),
            ),
            const SizedBox(height: 8),
            SegmentedButton<bool>(
              key: const Key('recover-mode'),
              segments: const [
                ButtonSegment(value: false, label: Text('4+ кода')),
                ButtonSegment(value: true, label: Text('Слова')),
              ],
              selected: {_byWords},
              onSelectionChanged: (s) =>
                  setState(() => _byWords = s.first),
            ),
            const SizedBox(height: 8),
            if (_byWords)
              TextField(
                key: const Key('recover-words'),
                controller: _words,
                maxLines: 4,
                // MINOR (UX-9): codes/words are machine tokens — no IME
                // autocorrect/capitalization tampering.
                autocorrect: false,
                enableSuggestions: false,
                textCapitalization: TextCapitalization.none,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                    labelText: '32 слова комплекта'),
              )
            else
              for (var i = 0; i < _codes.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TextField(
                    key: Key('recover-code-$i'),
                    controller: _codes[i],
                    autocorrect: false,
                    enableSuggestions: false,
                    textCapitalization: TextCapitalization.characters,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(labelText: 'Код ${i + 1}'),
                  ),
                ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('recover-password'),
              controller: _password,
              obscureText: true,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              decoration: const InputDecoration(
                  labelText: 'Новый пароль (мин. 12 символов)'),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!,
                    key: const Key('recover-error'),
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
            const SizedBox(height: 16),
            FilledButton(
              key: const Key('recover-submit'),
              onPressed: _busy ? null : _submit,
              child: _busy
                  ? const SizedBox(
                      height: 18,
                      width: 18,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Сбросить пароль'),
            ),
          ],
        ),
      ),
    );
  }
}
