import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/kit.dart';
import '../../util/applog.dart';
import '../user_error.dart';
import '../snack.dart';

/// Recovery Kit screen (RECOVERY_KIT_DESIGN D6).
///
/// Shows the 12 Shamir codes EXACTLY ONCE, right after generation; tapping a
/// code copies it. «Сохранить .pnkit» exports the sealed file through the
/// share sheet. The checkbox gate «я сохранил…» must be ticked before leaving
/// — an unticked exit is blocked with a soft-warning dialog («можете потерять
/// доступ навсегда»). After confirmation the codes are gone forever (nothing
/// stores them — rotation is the only way back), so the caller must not
/// re-show this screen.
class KitScreen extends StatefulWidget {
  final String account;
  final Future<ClientKit> Function(String account) generate;
  final Future<void> Function(Uint8List fileBytes) exportFile;
  final void Function(ClientKit kit) onConfirmed;

  const KitScreen({
    super.key,
    required this.account,
    required this.generate,
    required this.exportFile,
    required this.onConfirmed,
  });

  @override
  State<KitScreen> createState() => _KitScreenState();
}

class _KitScreenState extends State<KitScreen> {
  ClientKit? _kit;
  bool _busy = false;
  bool _saved = false;
  String? _error;

  Future<void> _generate() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final kit = await widget.generate(widget.account);
      AppLog.i('kit', 'Recovery Kit сгенерирован (коды показаны один раз)');
      if (!mounted) return;
      setState(() => _kit = kit);
    } catch (e) {
      AppLog.e('ui', 'kit generate failed: $e');
      if (mounted) setState(() => _error = userError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _export() async {
    final kit = _kit;
    if (kit == null) return;
    try {
      await widget.exportFile(kit.fileBytes);
    } catch (e) {
      AppLog.e('ui', 'kit export failed: $e');
      if (mounted) {
        setState(() => _error = 'не удалось сохранить файл: ${userError(e)}');
      }
    }
  }

  Future<void> _continue() async {
    final kit = _kit;
    if (kit == null || !_saved) return;
    widget.onConfirmed(kit);
    if (mounted) Navigator.of(context).pop();
  }

  Future<bool> _gatePop() async {
    if (_kit == null || _saved) return true;
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('kit-gate-dialog'),
        content: const Text(
            'Вы можете потерять доступ навсегда: после выхода коды больше '
            'нигде не показываются. Сохраните файл и ≥4 кода в двух местах.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Остаться')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Всё равно выйти')),
        ],
      ),
    );
    return leave ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final kit = _kit;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (!await _gatePop()) return;
        // exiting with the gate ticked == «Продолжить»: kit_fp подтверждается
        // через onConfirmed (локальный флаг pn.kit_created), иначе напоминание
        // о незащищённом хранилище останется.
        final kit = _kit;
        if (kit != null && _saved) widget.onConfirmed(kit);
        if (!context.mounted) return;
        Navigator.of(context).pop();
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Комплект восстановления')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (kit == null && !_busy) ...[
                const Text(
                  'Комплект не создан. Без него забытый пароль = безвозвратная '
                  'потеря заметок.',
                  key: Key('kit-banner'),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  key: const Key('kit-generate'),
                  onPressed: _generate,
                  child: const Text('Сгенерировать комплект'),
                ),
              ],
              if (_busy)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CircularProgressIndicator()),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(_error!,
                      key: const Key('kit-error'),
                      style:
                          TextStyle(color: Theme.of(context).colorScheme.error)),
                ),
              if (kit != null && !_busy) ...[
                const Text(
                  'Это последний момент, когда коды можно увидеть.',
                  key: Key('kit-last-chance'),
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                // NIT (UX-11): copy affordance must be discoverable
                const Text('Коснитесь кода, чтобы скопировать',
                    key: Key('kit-copy-hint'),
                    style: TextStyle(fontSize: 12)),
                const SizedBox(height: 12),
                // all 12 codes in one non-lazy list: every code widget exists
                // in the tree (scroll, not laziness, is how you see them all)
                ListView(
                  key: const Key('kit-codes'),
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  children: [
                    for (var i = 0; i < kit.codes.length; i++)
                      InkWell(
                        key: Key('kit-code-$i'),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          Clipboard.setData(ClipboardData(text: kit.codes[i]));
                          ScaffoldMessenger.of(context).showPnSnack(
                              SnackBar(
                                  content: Text('Код ${i + 1} скопирован'),
                                  duration:
                                      const Duration(milliseconds: 600)));
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          // MAJOR (UX-5): real monospace (pubspec RobotoMono);
                          // number column + Expanded code, 13sp / height 1.4
                          child: Row(
                            children: [
                              SizedBox(
                                width: 28,
                                child: Text(
                                  '${i + 1}.',
                                  style: const TextStyle(
                                      fontFamily: 'RobotoMono',
                                      fontSize: 13,
                                      height: 1.4),
                                ),
                              ),
                              Expanded(
                                child: Text(
                                  kit.codes[i],
                                  style: const TextStyle(
                                      fontFamily: 'RobotoMono',
                                      fontSize: 13,
                                      height: 1.4),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                FilledButton.tonalIcon(
                  key: const Key('kit-export'),
                  onPressed: _export,
                  icon: const Icon(Icons.save_alt),
                  label: const Text('Сохранить .pnkit'),
                ),
                const SizedBox(height: 12),
                CheckboxListTile(
                  key: const Key('kit-saved-gate'),
                  value: _saved,
                  onChanged: (v) => setState(() => _saved = v ?? false),
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text(
                      'Я сохранил файл и ≥4 кода в двух местах'),
                ),
                const SizedBox(height: 8),
                FilledButton(
                  key: const Key('kit-continue'),
                  onPressed: _saved ? _continue : null,
                  child: const Text('Продолжить'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
