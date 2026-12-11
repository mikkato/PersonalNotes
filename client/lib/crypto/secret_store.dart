import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

/// Секретное хранилище «ключ → строка» с платформенным бэкендом.
///
/// • Android (и прочие платформы с нормальным keychain-плагином) —
///   flutter_secure_storage (Keystore), как исторически.
/// • macOS — ФАЙЛ в Application Support (0600, атомарная запись tmp→rename).
///   Причина: ключевой доступ login.keychain на ad-hoc/self-signed сборках
///   требует пароль связки при каждом запуске (ACL привязана к cdhash,
///   а data-protection keychain без настоящей подписи пишет -34018).
///   Файл с правами 0600 — тот же контур защищённости, что у локальной
///   sqlite-БД, которая лежит рядом; формат данных не затронут.
///
/// Тесты: memStore (как раньше в MkSession/LlmSettingsStore).
abstract class SecretBackend {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> remove(String key);
}

class _KeychainBackend implements SecretBackend {
  static const _storage = FlutterSecureStorage(
      aOptions: AndroidOptions(encryptedSharedPreferences: true));

  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> remove(String key) => _storage.delete(key: key);
}

class _MacFileBackend implements SecretBackend {
  _MacFileBackend(this._file);
  final File _file;
  Map<String, String>? _cache;
  Future<void> _mutex = Future.value();

  Future<Map<String, String>> _load() async {
    if (_cache != null) return _cache!;
    try {
      _cache = Map<String, String>.from(
          jsonDecode(await _file.readAsString()) as Map);
    } catch (_) {
      _cache = {};
    }
    return _cache!;
  }

  Future<void> _save(Map<String, String> m) async {
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(jsonEncode(m));
    try {
      await Process.run('chmod', ['600', tmp.path]);
    } catch (_) {}
    await tmp.rename(_file.path);
  }

  /// все мутации строго последовательно (общий кэш + rename)
  Future<T> _locked<T>(Future<T> Function() body) {
    final next = _mutex.then((_) => body());
    _mutex = next.then((_) {}, onError: (_) {});
    return next;
  }

  @override
  Future<String?> read(String key) => _locked(() async {
        try {
          return (await _load())[key];
        } catch (_) {
          return null;
        }
      });

  @override
  Future<void> write(String key, String value) => _locked(() async {
        (await _load())[key] = value;
        await _save(_cache!);
      });

  @override
  Future<void> remove(String key) => _locked(() async {
        (await _load()).remove(key);
        await _save(_cache!);
      });
}

class SecretStore implements SecretBackend {
  SecretStore._(this._b);
  final SecretBackend _b;
  static SecretStore? _instance;

  /// Один экземпляр на процесс; инициализация ленивая (нужен path_provider).
  static Future<SecretStore> instance() async {
    if (_instance != null) return _instance!;
    if (Platform.isMacOS) {
      final dir = await getApplicationSupportDirectory();
      final f = File('${dir.path}/pn_secrets.json');
      try {
        await Process.run('chmod', ['700', dir.path]);
      } catch (_) {}
      _instance = SecretStore._(_MacFileBackend(f));
    } else {
      _instance = SecretStore._(_KeychainBackend());
    }
    return _instance!;
  }

  /// Тест/вне платформы: in-memory бэкенд.
  SecretStore.memory(Map<String, String> mem) : _b = _MemBackend(mem);

  @override
  Future<String?> read(String key) => _b.read(key);
  @override
  Future<void> write(String key, String value) => _b.write(key, value);
  @override
  Future<void> remove(String key) => _b.remove(key);
}

class _MemBackend implements SecretBackend {
  _MemBackend(this.m);
  final Map<String, String> m;
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> remove(String key) async => m.remove(key);
}
