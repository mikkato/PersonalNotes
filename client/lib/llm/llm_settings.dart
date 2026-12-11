import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Настройки ИИ-ассистента (v1.7.3). Разделение структурное:
/// URL/модель/вкл — SharedPreferences (не секреты); API-ключ — только
/// FlutterSecureStorage (Keystore), по образцу MkSession. Ключ никогда не
/// проезжает через AppSettings/SharedPreferences и не попадает в AppLog.
class LlmSettings {
  final String baseUrl; // https://.../v1 (OpenAI-совместимый, без /chat/completions)
  final String model;
  final bool enabled;
  final bool hasKey;

  const LlmSettings({
    this.baseUrl = '',
    this.model = '',
    this.enabled = false,
    this.hasKey = false,
  });

  bool get configured =>
      enabled && baseUrl.isNotEmpty && model.isNotEmpty && hasKey;

  LlmSettings copyWith(
          {String? baseUrl,
          String? model,
          bool? enabled,
          bool? hasKey}) =>
      LlmSettings(
          baseUrl: baseUrl ?? this.baseUrl,
          model: model ?? this.model,
          enabled: enabled ?? this.enabled,
          hasKey: hasKey ?? this.hasKey);
}

class LlmSettingsStore {
  // mOptions как в MkSession: data-protection keychain на ad-hoc сборке
  // не пишет (см. комментарий в crypto/session.dart)
  static const _storage = FlutterSecureStorage(
      aOptions: AndroidOptions(encryptedSharedPreferences: true),
      mOptions: MacOsOptions(useDataProtectionKeyChain: false));
  static const keyKey = 'pn.llm_key';
  static const _spBase = 'llm.baseUrl';
  static const _spModel = 'llm.model';
  static const _spEnabled = 'llm.enabled';
  // v1.7.6: черновик страницы эндпоинта. Несохранённый ввод жил только в
  // TextEditingController'ах — возврат после блокировки (стек гаснет на
  // UnlockScreen) обнулял форму. Черновик персистится на каждое изменение:
  // URL/модель в prefs, ключ в secure storage (тот же контур, что у ключа).
  static const _spDraftBase = 'llm.draft_base';
  static const _spDraftModel = 'llm.draft_model';
  static const draftKeyKey = 'pn.llm_key_draft';

  final Map<String, String>? _memStore;
  LlmSettingsStore({Map<String, String>? memStore}) : _memStore = memStore;

  Future<String?> _read(String key) async {
    if (_memStore != null) return _memStore[key];
    try {
      return await _storage.read(key: key).timeout(const Duration(seconds: 3));
    } catch (_) {
      return null; // вне Android/тесты: канал плагина может молчать
    }
  }

  Future<void> _write(String key, String value) async {
    if (_memStore != null) {
      _memStore[key] = value;
      return;
    }
    try {
      await _storage.write(key: key, value: value).timeout(const Duration(seconds: 3));
    } catch (_) {/* best-effort */}
  }

  Future<void> _remove(String key) async {
    if (_memStore != null) {
      _memStore.remove(key);
      return;
    }
    try {
      await _storage.delete(key: key).timeout(const Duration(seconds: 3));
    } catch (_) {/* best-effort */}
  }

  Future<LlmSettings> load() async {
    final sp = await SharedPreferences.getInstance();
    String? key;
    try {
      key = await _read(keyKey);
    } catch (_) {
      // тесты без плагина / сбой Keystore: ассистент просто «без ключа»
    }
    return LlmSettings(
      baseUrl: sp.getString(_spBase) ?? '',
      model: sp.getString(_spModel) ?? '',
      enabled: sp.getBool(_spEnabled) ?? false,
      hasKey: (key ?? '').isNotEmpty,
    );
  }

  /// Сохраняет невнесекретные поля. Ключ — отдельным методом [setApiKey].
  Future<LlmSettings> save(
      {required String baseUrl,
      required String model,
      required bool enabled}) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_spBase, baseUrl);
    await sp.setString(_spModel, model);
    await sp.setBool(_spEnabled, enabled);
    final key = await _read(keyKey);
    return LlmSettings(
        baseUrl: baseUrl,
        model: model,
        enabled: enabled,
        hasKey: (key ?? '').isNotEmpty);
  }

  /// '' стирает ключ.
  Future<void> setApiKey(String value) async {
    if (value.isEmpty) {
      await _remove(keyKey);
    } else {
      await _write(keyKey, value);
    }
  }

  Future<String?> apiKey() => _read(keyKey);

  // ---- черновик страницы эндпоинта (v1.7.6) ----

  /// Сохраняет несохранённый ввод формы (вызывается на каждое изменение —
  /// fire-and-forget из UI, поэтому ошибки глотаем внутри _write).
  Future<void> saveDraft(
      {required String baseUrl, required String model}) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_spDraftBase, baseUrl);
    await sp.setString(_spDraftModel, model);
  }

  Future<({String baseUrl, String model, bool hasKey})> loadDraft() async {
    final sp = await SharedPreferences.getInstance();
    final key = await _read(draftKeyKey);
    return (
      baseUrl: sp.getString(_spDraftBase) ?? '',
      model: sp.getString(_spDraftModel) ?? '',
      hasKey: (key ?? '').isNotEmpty,
    );
  }

  /// Черновик ключа — тоже секрет: пишет/стирает только secure storage.
  Future<void> saveDraftKey(String value) =>
      value.isEmpty ? _remove(draftKeyKey) : _write(draftKeyKey, value);

  Future<String?> draftApiKey() => _read(draftKeyKey);

  /// После успешного сохранения формы: черновик больше не нужен.
  Future<void> clearDraft() async {
    final sp = await SharedPreferences.getInstance();
    await sp.remove(_spDraftBase);
    await sp.remove(_spDraftModel);
    await _remove(draftKeyKey);
  }

  /// Вызывается из logout/clearAll: ключ провайдера не должен пережить выход.
  Future<void> wipe() async {
    await _remove(keyKey);
    await _remove(draftKeyKey);
  }
}

/// Валидация эндпоинта: только https (http режет Android-платформа для
/// targetSdk>=28 без networkSecurityConfig — разрешать его было бы ложным
/// обещанием работы).
String? validateLlmBaseUrl(String url) {
  final u = url.trim();
  if (u.isEmpty) return 'Укажите URL эндпоинта';
  final uri = Uri.tryParse(u);
  if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
    return 'URL не разобран';
  }
  if (uri.scheme != 'https') {
    return 'Только https:// (http не поддержан платформой)';
  }
  return null;
}
