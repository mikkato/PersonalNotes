import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/client.dart';
import '../../state/providers.dart';

/// BLOCKER-1: one and only access-token holder is accessTokenProvider in
/// providers.dart (orchestrator + ApiClient both read it — no second shadow
/// provider that could stay null while sync runs).
final apiClientProvider = Provider<ApiClient>((ref) {
  return ApiClient(
    baseUrl: ref.watch(serverUrlProvider),
    accessToken: () async => ref.read(accessTokenProvider),
    refreshToken: () async =>
        await ref.read(mkSessionProvider).refreshToken(),
    onRotated: (access, newRefresh) async {
      ref.read(accessTokenProvider.notifier).state = access;
      if (newRefresh != null) {
        await ref.read(mkSessionProvider).saveRefreshToken(newRefresh);
      }
    },
    onAuthLost: () async =>
        ref.read(lockedProvider.notifier).state = true,
  );
});

/// BLOCKER-1 flow mount: email+password → POST /api/auth/login → access into
/// accessTokenProvider, refresh into secure storage (design §7). Called by
/// LoginScreen and UnlockScreen once the MK is in hand.
Future<void> mountAuth(WidgetRef ref, String baseUrl, String email,
    String password, String deviceName) async {
  final client = ApiClient(
    baseUrl: baseUrl,
    accessToken: () async => ref.read(accessTokenProvider),
    refreshToken: () async =>
        await ref.read(mkSessionProvider).refreshToken(),
    onRotated: (access, newRefresh) async {
      ref.read(accessTokenProvider.notifier).state = access;
      if (newRefresh != null) {
        await ref.read(mkSessionProvider).saveRefreshToken(newRefresh);
      }
    },
    onAuthLost: () async =>
        ref.read(lockedProvider.notifier).state = true,
  );
  final res = await client.login(email, password, deviceName);
  final access = res['access'] as String?;
  if (access == null) {
    throw StateError('login response missing access token');
  }
  ref.read(accessTokenProvider.notifier).state = access;
  await ref.read(mkSessionProvider).saveAccessToken(access);
  final refresh = res['refresh'] as String?;
  if (refresh != null) {
    await ref.read(mkSessionProvider).saveRefreshToken(refresh);
  }
}
