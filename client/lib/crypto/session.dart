
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:pncore/pncore.dart' as core;

/// MK lifecycle (design §7): MK is never stored in plaintext settings; it goes
/// to flutter_secure_storage (Keystore-backed) so background sync can work
/// without re-unlock (design §4 freeze).
class MkSession {
  static const _storage = FlutterSecureStorage(
      aOptions: AndroidOptions(encryptedSharedPreferences: true));
  static const _mkKey = 'pn.mkHex';
  static const _refreshKey = 'pn.refresh';
  static const _accessKey = 'pn.access';
  // Biometric unlock (v1): a copy of the MK written ONLY after a successful
  // password unlock + explicit opt-in; read back after a biometric/device-PIN
  // challenge. Never touched by the password path unless the flag is on.
  static const _biometricMkKey = 'mk_unlock';

  Uint8List? _mk;
  final Map<String, String>? _memStore;

  Uint8List? get mk => _mk;
  bool get unlocked => _mk != null;

  MkSession({Map<String, String>? memStore}) : _memStore = memStore;

  Future<String?> _read(String key) => _memStore != null
      ? Future.value(_memStore[key])
      : _storage.read(key: key);

  Future<void> _write(String key, String value) async {
    if (_memStore != null) {
      _memStore[key] = value;
      return;
    }
    await _storage.write(key: key, value: value);
  }

  Future<void> _remove(String key) async {
    if (_memStore != null) {
      _memStore.remove(key);
      return;
    }
    await _storage.delete(key: key);
  }

  /// Wipes MK + tokens (logout, BLOCKER-1).
  Future<void> clearAll() async {
    _mk = null;
    await _remove(_mkKey);
    await _remove(_accessKey);
    await _remove(_refreshKey);
    await wipeBiometricMk();
  }

  // ---- biometric unlock (v1) ----

  /// Persist the unlocked MK for the biometric/device-PIN path (best-effort
  /// like setMk; keystore failures never break the password path).
  Future<void> storeBiometricMk(Uint8List mk) async {
    try {
      await _write(_biometricMkKey, _hex(mk));
    } catch (_) {}
  }

  /// null when absent/stale (flag exists but bytes were wiped) — caller
  /// clears the flag and falls back to the password silently.
  Future<Uint8List?> readBiometricMk() async {
    try {
      final h = await _read(_biometricMkKey);
      return h == null ? null : _fromHex(h);
    } catch (_) {
      return null;
    }
  }

  Future<void> wipeBiometricMk() async {
    try {
      await _remove(_biometricMkKey);
    } catch (_) {}
  }

  /// Test hook: inject MK in memory without secure storage.
  void mkOverrideForTest(Uint8List v) => _mk = v;

  /// v1.2 «автоблокировка»: drop the in-memory MK only — pn.mk stays in
  /// secure storage so the background WorkManager sync keeps working exactly
  /// as before (frozen decision §4). The UI gate re-asks password/biometric.
  void lockInMemory() => _mk = null;

  Future<void> setMk(Uint8List mk) async {
    _mk = mk;
    try {
      await _write(_mkKey, _hex(mk));
    } catch (_) {
      // keystore unavailable (tests / locked device): session still works in
      // memory; persistence is best-effort (design §7).
    }
  }

  Future<bool> restore() async {
    String? h;
    try {
      h = await _read(_mkKey);
    } catch (_) {
      h = null;
    }
    if (h == null) return false;
    try {
      // v1.7.9 (I4): битый/обрезанный hex в хранилище не должен уронить
      // авторазблокировку unhandled-исключением (shell._onResumed зовёт
      // restore() без обработчика).
      _mk = _fromHex(h);
    } catch (_) {
      await clear();
      return false;
    }
    return true;
  }

  Future<void> clear() async {
    _mk = null;
    try {
      await _remove(_mkKey);
    } catch (_) {}
  }

  Future<String?> refreshToken() async {
    try {
      return await _read(_refreshKey);
    } catch (_) {
      return null;
    }
  }

  Future<void> saveRefreshToken(String t) async {
    try {
      await _write(_refreshKey, t);
    } catch (_) {}
  }

  /// BLOCKER-1: access token persisted so background sync (WorkManager) and
  /// boot-refresh can use it without UI. Best-effort like setMk.
  Future<String?> accessToken() async {
    try {
      return await _read(_accessKey);
    } catch (_) {
      return null;
    }
  }

  Future<void> saveAccessToken(String t) async {
    try {
      await _write(_accessKey, t);
    } catch (_) {}
  }

  /// v1.3: access-токен получил 401 — выбрасываем его (in-memory в вызывающем
  /// слое и здесь в хранилище), чтобы ensureAccessToken пошёл по refresh.
  Future<void> invalidateAccessToken() async {
    try {
      await _remove(_accessKey);
    } catch (_) {}
  }

  /// BLOCKER-1: ensures a live access token before any authenticated call.
  /// Uses in-memory [current] first, then persisted access, then rotates the
  /// refresh token via POST /api/auth/refresh. Returns null if unauthenticated.
  /// [http] injectable for tests; defaults to dart:io HttpClient via IoTransport.
  Future<String?> ensureAccessToken(
      String baseUrl, Future<({int status, Map body})> Function(
              String url, Map<String, dynamic> json)
          post,
      {String? current}) async {
    final mem = current;
    if (mem != null && mem.isNotEmpty) return mem;
    final stored = await accessToken();
    if (stored != null && stored.isNotEmpty) return stored;
    final refresh = await refreshToken();
    if (refresh == null || refresh.isEmpty) return null;
    final r = await post('$baseUrl/api/auth/refresh', {'refresh': refresh});
    if (r.status != 200) return null;
    final access = r.body['access'] as String?;
    if (access == null) return null;
    await saveAccessToken(access);
    final newRefresh = r.body['refresh'] as String?;
    if (newRefresh != null) await saveRefreshToken(newRefresh);
    return access;
  }

  static String _hex(Uint8List b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  static Uint8List _fromHex(String s) {
    final out = Uint8List(s.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(s.substring(2 * i, 2 * i + 2), radix: 16);
    }
    return out;
  }
}

/// All pncore crypto/merge work runs here (design §7: crypto always in
/// `CryptoIsolate`; Argon2 blocks for ~10s+ → UI must stay alive).
class CryptoIsolate {
  static Future<Uint8List> mkFromPassword(String email, String password) =>
      compute(_mkJob, (email, password));

  static Future<({String text, Map meta})> unseal(
      String itemId, Uint8List mk, String envelopeB64) async {
    final t = await compute(_unsealJob, (itemId, mk, envelopeB64));
    return (text: t.$1, meta: t.$2);
  }

  static Future<String> seal(
          String itemId, Uint8List mk, String text, Map meta) =>
      compute(_sealJob, (itemId, mk, text, meta));
}

Uint8List _mkJob((String, String) a) => core.mkFromPassword(a.$1, a.$2);

(String, Map) _unsealJob((String, Uint8List, String) a) {
  final r = core.unsealNote(a.$1, a.$2, a.$3);
  return (r.text, r.meta);
}

String _sealJob((String, Uint8List, String, Map) a) =>
    core.sealNote(a.$1, a.$2, a.$3, a.$4);
