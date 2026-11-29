import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/kit.dart';
import '../../state/api_provider.dart';
import '../../state/providers.dart';
import 'recover_screen.dart';
import 'unlock_screen.dart';

/// Login: server URL + email + password (design §6 — no register button,
/// no recovery-kit button in M2). Server checks the password itself (§7);
/// MK derivation happens on the Unlock screen.
class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _server = TextEditingController();
  final _email = TextEditingController();
  final _pw = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _server.dispose();
    _email.dispose();
    _pw.dispose();
    super.dispose();
  }

  /// D6 wiring: wizard uses the real crypto + recovery-reset endpoint; the
  /// restored MK goes to MkSession (D4: no re-derivation from the new pw).
  RecoverScreen _recoverScreen() => RecoverScreen(
        restore: (bytes, email, words, codes) => restoreMkFromFile(bytes, email,
            words: words.isNotEmpty ? words : null,
            codes: codes.isNotEmpty ? codes : null),
        reset: (email, keycheckHex, password) async {
          final v = await verifierHex(email, password);
          await recoveryReset(ref, _serverUrl(),
              email: email,
              keycheckHex: keycheckHex,
              password: password,
              verifierHex: v);
        },
        onMkRestored: (mk) => ref.read(mkSessionProvider).setMk(mk),
        onDone: () => Navigator.of(context).pop(),
      );

  String _serverUrl() {
    final t = _server.text.trim();
    return t.isNotEmpty ? t : ref.read(serverUrlProvider);
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final dao = ref.read(daoProvider);
      final settings = ref.read(settingsProvider);
      await dao.metaSet('server_url', _server.text.trim());
      await dao.metaSet('email', _email.text.trim().toLowerCase());
      await dao.metaSet('device_name', settings.deviceName);
      ref.read(serverUrlProvider.notifier).state = _server.text.trim();
      ref.read(emailProvider.notifier).state = _email.text.trim().toLowerCase();
      // BLOCKER-1: login issues access+refresh; mount them before Unlock.
      await mountAuth(ref, _server.text.trim(),
          _email.text.trim().toLowerCase(), _pw.text, settings.deviceName);
      if (!mounted) return;
      await Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => const UnlockScreen()));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('PersonalNotes')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                TextField(
                  controller: _server,
                  decoration: const InputDecoration(labelText: 'Сервер (https://…)'),
                  keyboardType: TextInputType.url,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _email,
                  decoration: const InputDecoration(labelText: 'Email'),
                  keyboardType: TextInputType.emailAddress,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _pw,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: 'Пароль'),
                  onSubmitted: (_) => _submit(),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_error!,
                        style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: _busy ? null : _submit,
                  child: _busy
                      ? const SizedBox(
                          height: 18,
                          width: 18,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('Войти'),
                ),
                // D6: «Забыли пароль?» -> wizard (.pnkit + words/codes)
                TextButton(
                  key: const Key('login-forgot-password'),
                  onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => _recoverScreen())),
                  child: const Text('Забыли пароль?'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
