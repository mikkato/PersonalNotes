import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/rekey.dart';
import '../../state/providers.dart';

/// v1.7.8: баннер «Не читается текущим ключом» + кнопка «Расшифровать».
/// Показывается на главном экране ровно когда в списке есть хотя бы одна
/// нечитаемая строка; после успешной расшифровки строк не остаётся и
/// баннер исчезает сам (данных о состоянии не дублируем).
class UndecryptableBanner extends ConsumerWidget {
  const UndecryptableBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final broken = ref.watch(notesProvider
        .select((s) => s.notes.any((n) => n.undecryptable)));
    if (!broken) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    return Material(
      key: const Key('rekey-banner'),
      color: cs.errorContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            Icon(Icons.lock_outline, size: 18, color: cs.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Часть заметок не читается текущим ключом',
                style: TextStyle(fontSize: 13, color: cs.onErrorContainer),
              ),
            ),
            TextButton(
              key: const Key('rekey-open'),
              onPressed: () => showRekeyDialog(context, ref),
              child: const Text('Расшифровать'),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> showRekeyDialog(BuildContext context, WidgetRef ref) {
  return showDialog<void>(
    context: context,
    builder: (_) => const _RekeyDialog(),
  );
}

class _RekeyDialog extends ConsumerStatefulWidget {
  const _RekeyDialog();

  @override
  ConsumerState<_RekeyDialog> createState() => _RekeyDialogState();
}

class _RekeyDialogState extends ConsumerState<_RekeyDialog> {
  late final TextEditingController _email =
      TextEditingController(text: ref.read(emailProvider) ?? '');
  final _pw = TextEditingController();
  bool _busy = false;
  String? _error;
  bool _done = false;

  @override
  void dispose() {
    _email.dispose();
    _pw.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final r = await ref.read(rekeyServiceProvider).rekey(
          email: _email.text, password: _pw.text);
      if (!mounted) return;
      switch (r) {
        case RekeyResult.ok:
          setState(() {
            _busy = false;
            _done = true;
          });
        case RekeyResult.rejected:
          setState(() {
            _busy = false;
            _error =
                'Этот ключ не открыл ни одной заметки — проверьте почту и пароль';
          });
        case RekeyResult.noNotes:
          setState(() {
            _busy = false;
            _error = 'Нет заметок для проверки ключа';
          });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Сбой проверки ключа, попробуйте ещё раз';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const Key('rekey-dialog'),
      title: const Text('Расшифровать заметки'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('Введите почту и пароль аккаунта, которым были '
              'зашифрованы заметки. Ключ проверяется на самих заметках — '
              'неподходящий ключ ничего не меняет.',
              style: TextStyle(fontSize: 13)),
          const SizedBox(height: 12),
          TextField(
            key: const Key('rekey-email'),
            controller: _email,
            enabled: !_busy,
            keyboardType: TextInputType.emailAddress,
            decoration: const InputDecoration(labelText: 'Почта'),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('rekey-password'),
            controller: _pw,
            enabled: !_busy,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Пароль'),
            onSubmitted: (_) => _busy ? null : _run(),
          ),
          if (_busy) ...[
            const SizedBox(height: 16),
            const LinearProgressIndicator(minHeight: 3),
            const SizedBox(height: 8),
            const Text('Проверяю ключ — это займёт ~10 секунд…',
                key: Key('rekey-spinner-label'), style: TextStyle(fontSize: 12)),
          ],
          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(_error!,
                key: const Key('rekey-error'),
                style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.error)),
          ],
        ],
      ),
      actions: _done
          ? [
              FilledButton(
                  key: const Key('rekey-close'),
                  onPressed: () {
                    // баннер и строки обновит refresh() в rekey(); здесь
                    // только закрываем диалог
                    Navigator.of(context).pop();
                    ScaffoldMessenger.of(context)
                      ..clearSnackBars()
                      ..showSnackBar(const SnackBar(
                          key: Key('rekey-done-snackbar'),
                          content: Text('Заметки расшифрованы')));
                  },
                  child: const Text('Готово')),
            ]
          : [
              TextButton(
                  onPressed: _busy ? null : () => Navigator.of(context).pop(),
                  child: const Text('Отмена')),
              FilledButton(
                  key: const Key('rekey-submit'),
                  onPressed: _busy ? null : _run,
                  child: const Text('Проверить ключ')),
            ],
    );
  }
}
