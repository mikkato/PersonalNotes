import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';

import '../state/providers.dart';

/// Sentinel: the biometric/device-PIN challenge completed but the user failed
/// it (or cancelled/plugin error). Mapped to RU copy by userError()
/// (ui/user_error.dart) — raw errors stay in debugPrint at the call site.
class BiometricAuthFailed implements Exception {
  final String reason;
  const BiometricAuthFailed([this.reason = 'failed']);
}

/// local_auth facade for the unlock feature (v1, zero-knowledge-honest):
/// biometrics OR device credential (biometricOnly:false — we never invent an
/// app-level PIN). Capability probe is cheap (one platform call), so the
/// cache is invalidated on app resume — biometrics/PIN can be enrolled or
/// removed while the process is alive, and a stale `false` would hide the
/// opt-in forever, a stale `true` would offer a dead button.
class BiometricUnlock {
  final LocalAuthentication _auth = LocalAuthentication();
  bool? _deviceSupported;

  /// True while a system auth sheet is up. Confirming a device credential
  /// pauses the app (Android keyguard), which the v1.2 auto-lock would read
  /// as «user left» and kill the in-flight challenge (mk nulled mid-flow =>
  /// 'no-session'). The lifecycle lock consults this flag and stands down.
  bool authInProgress = false;

  /// canAuthenticate-style check: biometrics available OR device-credential
  /// fallback usable (Android: BiometricManager canAuthenticate with
  /// BIOMETRIC_STRONG | DEVICE_CREDENTIAL behind isDeviceSupported()).
  Future<bool> deviceSupported() async =>
      _deviceSupported ??= await _probeSupported();

  /// Drop the cached capability so the next [deviceSupported] re-probes
  /// (cheap call; called on app resume and by Settings after changes).
  void invalidateCapabilityCache() => _deviceSupported = null;

  Future<bool> _probeSupported() async {
    try {
      return await _auth.isDeviceSupported();
    } catch (_) {
      // plugin missing (tests on desktop hosts) / unavailable => unsupported
      return false;
    }
  }

  /// Prompt the system sheet; returns true on success, throws
  /// [BiometricAuthFailed] on a failed/cancelled challenge or plugin error.
  Future<bool> ensureAuthenticated() async {
    authInProgress = true;
    try {
      final ok = await _auth.authenticate(
        localizedReason: 'Личные заметки',
        options: const AuthenticationOptions(
          biometricOnly: false,
          stickyAuth: true,
          useErrorDialogs: false,
        ),
      );
      if (!ok) throw const BiometricAuthFailed();
      return true;
    } on BiometricAuthFailed {
      rethrow;
    } catch (_) {
      // PlatformException / PasscodeNotSet / LockedOut etc. — the UI only
      // needs «Не вышло, используйте пароль».
      throw const BiometricAuthFailed('error');
    } finally {
      authInProgress = false;
    }
  }
}

final biometricUnlockProvider =
    Provider<BiometricUnlock>((ref) => BiometricUnlock());

/// Device capability (cached per app launch via BiometricUnlock).
final deviceSupportsBiometricsProvider = FutureProvider<bool>(
    (ref) => ref.watch(biometricUnlockProvider).deviceSupported());

/// Unlock-screen button / Settings tile gate: opt-in flag persisted AND the
/// device can actually authenticate (flag alone is not enough — enrolled
/// biometrics or a PIN may have been removed since opt-in).
final canBiometricUnlockProvider = FutureProvider<bool>((ref) async {
  final flag = await ref.watch(daoProvider).metaGet('biometric_unlock');
  if (flag != '1') return false;
  return ref.watch(deviceSupportsBiometricsProvider.future);
});

/// Settings tile switch state: the persisted opt-in flag alone (regardless of
/// current device capability — the tile's support check is separate).
final biometricEnabledProvider =
    FutureProvider<bool>((ref) async {
  final flag = await ref.watch(daoProvider).metaGet('biometric_unlock');
  return flag == '1';
});
