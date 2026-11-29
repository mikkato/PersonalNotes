import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/kit.dart';
import '../../crypto/session.dart';
import '../../state/api_provider.dart';
import '../../state/providers.dart';
import '../recover_flow.dart';
import '../shell.dart';
import 'kit_screen.dart';

/// Unlock: password → mkFromPassword in isolate (compute), spinner
/// «Это займёт ~10 секунд» (design D3/§6).
class UnlockScreen extends ConsumerStatefulWidget {
  const UnlockScreen({super.key});

  @override
  ConsumerState<UnlockScreen> createState() => _UnlockScreenState();
}

class _UnlockScreenState extends ConsumerState<UnlockScreen>
    with SingleTickerProviderStateMixin {
  final _pw = TextEditingController();
  bool _busy = false;
  String? _error;
  late final AnimationController _shake;
  // UX-3: «Забыли пароль?» needs the stored server url (same source as
  // _maybeShowKitScreen reads).
  String? _serverUrl;

  @override
  void initState() {
    super.initState();
    _shake = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 300))
      ..value = 1; // иначе FadeTransition стартует с opacity 0 — форма невидима
    ref.read(daoProvider).metaGet('server_url').then((v) {
      if (mounted && v is String && v.isNotEmpty) _serverUrl = v;
    });
  }

  @override
  void dispose() {
    _pw.dispose();
    _shake.dispose();
    super.dispose();
  }

  Future<void> _unlock() async {
    final email = ref.read(emailProvider);
    if (email == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final mk = await CryptoIsolate.mkFromPassword(email, _pw.text);
      await ref.read(mkSessionProvider).setMk(mk);
      // BLOCKER-1: re-issue access/refresh on every unlock (server checks pw;
      // the same MK derivation proves it). Refresh lives in secure storage.
      try {
        final stored = await ref.read(daoProvider).metaGet('server_url');
        final url = stored is String ? stored : ref.read(serverUrlProvider);
        await mountAuth(ref, url, email, _pw.text,
            ref.read(settingsProvider).deviceName);
      } catch (_) {
        // offline unlock still works; orchestrator rotates refresh on demand
      }
      if (!mounted) return;
      await ref.read(notesProvider.notifier).refresh();
      if (!mounted) return;
      ref.read(lockedProvider.notifier).state = false;
      Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const ShellScreen()), (_) => false);
      // kick a background sync after unlock
      ref.read(orchestratorProvider).syncNow();
      // D6 deterministic trigger: first unlock + server says kit missing →
      // Recovery Kit wizard (only on an explicit created:false response;
      // network errors must NOT nag).
      unawaited(_maybeShowKitScreen(email));
    } catch (e) {
      _shake.forward(from: 0);
      if (mounted) setState(() => _error = 'Не удалось разблокировать');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _maybeShowKitScreen(String email) async {
    try {
      final dao = ref.read(daoProvider);
      final stored = await dao.metaGet('server_url');
      final url = stored is String && stored.isNotEmpty
          ? stored
          : ref.read(serverUrlProvider);
      final status = await kitStatus(ref, url, email);
      if (status.created || !mounted) return;
      // D6: capture MK + session NOW — this screen is removed from the tree
      // right after unlock; touching `ref` from KitScreen callbacks later
      // throws "Cannot use ref after the widget was disposed".
      final mk = ref.read(mkSessionProvider).mk;
      if (mk == null) return;
      final api = ref.read(apiClientProvider);
      Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => KitScreen(
                email: email,
                generate: (e) => generateClientKit(e, mk),
                exportFile: (bytes) async {
                  await exportKitFile(bytes);
                },
                onConfirmed: (kit) async {
                  // D3: server truth for the badge + recovery is kit_fp —
                  // publish it now (PUT /api/auth/kit also stamps created_at).
                  try {
                    await api.kitRotate(kit.kitFpHex);
                  } catch (_) {
                    // offline: kit stays local; next unlock re-offers upload
                    // via Settings (out of v1 scope) — codes were shown once.
                  }
                },
              )));
    } catch (_) {
      // kit-status unreachable — silent (no nagging on transport errors)
    }
  }

  @override
  Widget build(BuildContext context) {
    // brief §2.5: back on the unlock gate exits the app (nothing to go back to)
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) SystemNavigator.pop();
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Разблокировка')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: FadeTransition(
                  opacity: _shake.view,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      TextField(
                        key: const Key('unlock-password'),
                        controller: _pw,
                        obscureText: true,
                        enabled: !_busy,
                        textInputAction: TextInputAction.done,
                        decoration: const InputDecoration(labelText: 'Пароль'),
                        onSubmitted: (_) => _unlock(),
                      ),
                      if (_busy) ...[
                        const SizedBox(height: 24),
                        const CircularProgressIndicator(),
                        const SizedBox(height: 12),
                        const Text('Это займёт ~10 секунд…',
                            key: Key('unlock-spinner-label')),
                      ],
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(_error!,
                              style: TextStyle(
                                  color: Theme.of(context).colorScheme.error)),
                        ),
                      if (!_busy) ...[
                        const SizedBox(height: 16),
                        FilledButton(
                          key: const Key('unlock-submit'),
                          onPressed: _unlock,
                          child: const Text('Разблокировать'),
                        ),
                        // UX-3: no dead-end — recovery entry from the unlock
                        // gate too (same wizard as login_screen).
                        TextButton(
                          key: const Key('unlock-forgot-password'),
                          onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                  builder: (_) => recoverFlow(ref,
                                      serverUrl: () => _serverUrl ??
                                          ref.read(serverUrlProvider),
                                      email: ref.read(emailProvider),
                                      onDone: () =>
                                          Navigator.of(context).pop()))),
                          child: const Text('Забыли пароль?'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
