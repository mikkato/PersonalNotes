/// Ватчдог доступности ИИ-ассистента (v1.9.12+, «умные дубликаты»).
/// Проверка дешёвая и редкая: статус кэшируется на 5 минут, вне сети —
/// мгновенный offline без пинга (connectivity_plus), повторные проверки во
/// время полёта схлопываются. UI включает/гасит опции по state.usable.
/// Периодического фоновое пинга НЕТ — проверка по требованию (открытие
/// экрана/тап), чтобы не грузить процессор.
library;

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';
import '../util/applog.dart';
import 'llm_client.dart';
import 'llm_settings.dart';

class LlmHealth {
  final bool? ok; // null — ещё не проверяли
  final DateTime? checkedAt;
  final String? reason; // текст для UI, когда ok == false
  const LlmHealth({this.ok, this.checkedAt, this.reason});

  bool get usable => ok == true;
}

class LlmHealthNotifier extends StateNotifier<LlmHealth> {
  /// 5 минут — баланс между «устарел» и «не долбим сервер».
  static const _ttl = Duration(minutes: 5);

  /// Тестовые швы (по образцу orchestrator): плагин connectivity в
  /// виджет-тестах отсутствует — подписка и проверка ленивые и в try/catch.
  static Future<List<ConnectivityResult>> Function() checkConnectivity =
      () => Connectivity().checkConnectivity();
  static Stream<List<ConnectivityResult>> Function() connectivityChanges =
      () => Connectivity().onConnectivityChanged;

  final Ref _ref;
  DateTime? _lastCheck;
  bool _inflight = false;
  bool _watchingNet = false;
  StreamSubscription<List<ConnectivityResult>>? _netSub;

  LlmHealthNotifier(this._ref) : super(const LlmHealth()) {
    // смена настроек/ключа — кэш статуса невалиден
    _ref.listen<LlmSettings>(llmSettingsProvider, (_, __) {
      _lastCheck = null;
      state = const LlmHealth();
    });
  }

  /// Подписка на обрыв сети — лениво (в тестовом окружении плагина нет).
  void _startNetWatch() {
    if (_watchingNet) return;
    _watchingNet = true;
    try {
      _netSub = connectivityChanges().listen((r) {
        if (r.contains(ConnectivityResult.none)) {
          _lastCheck = DateTime.now();
          state = const LlmHealth(
              ok: false, reason: 'нет сети — ИИ недоступен');
        }
      }, onError: (_) {
        _watchingNet = false; // плагин умер — живём без reactive-обрыва
      });
    } catch (_) {
      _watchingNet = false; // нет плагина — просто без reactive-обрыва
    }
  }

  @override
  void dispose() {
    _netSub?.cancel();
    super.dispose();
  }

  /// Проверить при необходимости (кэш 5 мин); [force] — принудительно.
  Future<void> check({bool force = false}) async {
    final client = _ref.read(llmClientProvider);
    final settings = _ref.read(llmSettingsProvider);
    if (client == null || !settings.configured) {
      _lastCheck = DateTime.now();
      state = const LlmHealth(
          ok: false, reason: 'ИИ-ассистент не настроен или выключен');
      return;
    }
    final fresh =
        _lastCheck != null && DateTime.now().difference(_lastCheck!) < _ttl;
    if (!force && (state.ok == true || state.ok == false) && fresh) return;
    if (_inflight) return;
    _inflight = true;
    try {
      final conn = await checkConnectivity();
      if (conn.contains(ConnectivityResult.none)) {
        _lastCheck = DateTime.now();
        state = const LlmHealth(ok: false, reason: 'нет сети — ИИ недоступен');
        return;
      }
      final key =
          await _ref.read(llmSettingsProvider.notifier).apiKey() ?? '';
      final ok = await client.testConnection(
          baseUrl: settings.baseUrl, apiKey: key, model: settings.model);
      final now = DateTime.now();
      _lastCheck = now;
      state = LlmHealth(
          ok: ok,
          checkedAt: now,
          reason: ok ? null : 'ИИ не отвечает — проверьте эндпоинт и ключ');
      AppLog.i('llm', 'health-check: ok=$ok');
    } on LlmError catch (e) {
      AppLog.i('llm', 'health-check ошибка: $e');
      final now = DateTime.now();
      _lastCheck = now;
      state = LlmHealth(ok: false, checkedAt: now, reason: switch (e.kind) {
        'auth' => 'Ключ отклонён (401) — проверьте эндпоинт и ключ',
        'rate' => 'Лимит запросов (429)',
        'timeout' => 'Эндпоинт не ответил за 15 с',
        'offline' => 'Нет связи с эндпоинтом',
        'http' => 'Эндпоинт отвечает ${e.status ?? ''}, но не как OpenAI — '
            'проверьте URL (обычно нужен /v1)',
        _ => 'ИИ недоступен: ${e.kind}',
      });
    } catch (e) {
      AppLog.i('llm', 'health-check исключение: $e');
      final now = DateTime.now();
      _lastCheck = now;
      state =
          LlmHealth(ok: false, checkedAt: now, reason: 'ИИ недоступен');
    } finally {
      _inflight = false;
    }
  }
}

final llmHealthProvider =
    StateNotifierProvider<LlmHealthNotifier, LlmHealth>((ref) {
  final n = LlmHealthNotifier(ref);
  return n;
});
