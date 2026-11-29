import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/client.dart';
import '../../util/applog.dart';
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
  AppLog.i('auth', 'логин на сервер принят (device: $deviceName)');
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

/// v1.2 ФИЧА 5: переиспользуемая проба кредов на новом сервере (тот же
/// POST /api/auth/login что mountAuth, но без привязки к WidgetRef — чтобы
/// миграцию можно было тестировать). Возвращает access; 401 бросает
/// core.HttpError(401) — «неверный пароль или сервер не знает этого
/// пользователя» (сервер различать 401/404 не хочет намеренно).
Future<({String access, String? refresh})> loginProbe(
    String url, String email, String password, String deviceName) async {
  final client = ApiClient(
      baseUrl: url, accessToken: () async => null, refreshToken: () async => null);
  final res = await client.login(email, password, deviceName);
  AppLog.i('auth', 'логин на сервер принят (device: $deviceName)');
  final access = res['access'] as String?;
  if (access == null) {
    throw StateError('login response missing access token');
  }
  return (access: access, refresh: res['refresh'] as String?);
}

// ---------- recovery kit endpoints (RECOVERY_KIT_DESIGN D3/D4/D6) ----------
// Thin wrappers over ApiClient so widgets/tests go through one provider graph.

/// GET /api/auth/kit-status?email= — D3 deterministic trigger for KitScreen.
Future<({bool created, String? createdAt})> kitStatus(
        WidgetRef ref, String baseUrl, String email) =>
    ApiClient(
            baseUrl: baseUrl,
            accessToken: () async => ref.read(accessTokenProvider),
            refreshToken: () async =>
                await ref.read(mkSessionProvider).refreshToken())
        .kitStatus(email);

/// POST /api/auth/recovery-reset (no auth): keycheck + new verifier +
/// kdfParams for the new password. Throws DioException on 403/429.
Future<void> recoveryReset(WidgetRef ref, String baseUrl,
        {required String email,
        required String keycheckHex,
        required String password,
        required String verifierHex,
        Map<String, dynamic>? kdfParams}) =>
    ApiClient(
            baseUrl: baseUrl,
            accessToken: () async => ref.read(accessTokenProvider),
            refreshToken: () async =>
                await ref.read(mkSessionProvider).refreshToken())
        .recoveryReset(
            email: email,
            keycheck: keycheckHex,
            password: password,
            verifier: verifierHex,
            kdfParams: kdfParams);

/// PUT /api/auth/kit {kitFp} (auth): kit rotation (D6).
Future<void> kitRotate(WidgetRef ref, String baseUrl, String kitFpHex) =>
    ref.read(apiClientProvider).kitRotate(kitFpHex);
