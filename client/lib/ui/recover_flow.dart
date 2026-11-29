import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../crypto/kit.dart';
import '../state/api_provider.dart';
import '../state/providers.dart';
import 'screens/recover_screen.dart';

/// Single construction site for the recovery wizard (D6), used by BOTH
/// LoginScreen («Забыли пароль?») and UnlockScreen (dead-end fix, UX-3):
/// wizard uses the real crypto + recovery-reset endpoint; the restored MK
/// goes to MkSession (D4: no re-derivation from the new pw).
RecoverScreen recoverFlow(WidgetRef ref,
    {required String Function() serverUrl,
    required String? email,
    required VoidCallback onDone}) {
  final initialEmail = email ?? ref.read(emailProvider) ?? '';
  return RecoverScreen(
    initialEmail: initialEmail,
    restore: (bytes, email, words, codes) => restoreMkFromFile(bytes, email,
        words: words.isNotEmpty ? words : null,
        codes: codes.isNotEmpty ? codes : null),
    reset: (email, keycheckHex, password) async {
      final v = await verifierHex(email, password);
      await recoveryReset(ref, serverUrl(),
          email: email,
          keycheckHex: keycheckHex,
          password: password,
          verifierHex: v);
    },
    onMkRestored: (mk) => ref.read(mkSessionProvider).setMk(mk),
    onDone: onDone,
  );
}
