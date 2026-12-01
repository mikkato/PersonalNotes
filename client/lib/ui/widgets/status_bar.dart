import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../../sync/counting_transport.dart' show formatBytes;
import '../../sync/orchestrator.dart';
import '../../sync/ping.dart';

/// v1.4.1: строка статуса внизу главного экрана —
/// «N заметок · размер · статус синхронизации» + сфера доступности сервера:
///  • зелёная — сервер отвечает;
///  • красная — есть сеть, но сервер недоступен/ошибка синхронизации;
///  • серая — сети нет вовсе (airplane mode).
/// Пинг живой, но щадящий: при старте, на resume-возврате и каждые 2 мин;
/// плюс мгновенная реакция на смену connectivity.
class SyncStatusBar extends ConsumerStatefulWidget {
  const SyncStatusBar({super.key, this.ping = pingServer, this.connectivity});
  final Future<({int ms, int status})> Function(String url, {String? token})
      ping;
  /// инъектируемый connectivity (тесты); по умолчанию — плагин
  final Future<List<ConnectivityResult>> Function()? connectivity;

  @override
  ConsumerState<SyncStatusBar> createState() => _SyncStatusBarState();
}

enum _Server { gray, green, red }

class _SyncStatusBarState extends ConsumerState<SyncStatusBar>
    with WidgetsBindingObserver {
  _Server _server = _Server.gray;
  StreamSubscription<List<ConnectivityResult>>? _sub;
  Timer? _timer;
  bool _lastWasNone = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startWatching();
    _timer = Timer.periodic(const Duration(minutes: 2), (_) => _probe());
    _probe();
  }

  void _startWatching() {
    // плагин живёт только на Android — на тест-хостах стрима нет
    if (!mounted) return;
    try {
      _sub = Connectivity().onConnectivityChanged.listen((r) {
        final none = r.isEmpty || r.every((e) => e == ConnectivityResult.none);
        if (none) {
          if (mounted) setState(() => _server = _Server.gray);
        } else {
          _probe();
        }
      });
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _probe();
  }

  Future<void> _probe() async {
    if (!mounted) return;
    // v1.8.0: в локальном режиме не дёргаем сеть вообще (ни ping, ни
    // connectivity-решение не нужно — фаза 'local' рисуется текстом)
    if (await ref.read(daoProvider).metaGet('local_only') == '1') {
      if (mounted) setState(() => _server = _Server.gray);
      return;
    }
    List<ConnectivityResult> conn = const [];
    try {
      conn = await (widget.connectivity ??
              (() => Connectivity().checkConnectivity()))();
    } catch (_) {
      // нет плагина (тесты) — судим только по фазе синхронизации
    }
    final none = conn.isNotEmpty && conn.every((e) => e == ConnectivityResult.none);
    _lastWasNone = none;
    if (none) {
      if (mounted) setState(() => _server = _Server.gray);
      return;
    }
    final sync = ref.read(syncStatusProvider).valueOrNull ??
        const SyncStatus();
    if (sync.phase == 'syncing') return; // не перекрашиваем посреди хода
    try {
      final stored = await ref.read(daoProvider).metaGet('server_url');
      final url = (stored is String && stored.isNotEmpty)
          ? stored
          : ref.read(serverUrlProvider);
      final token = ref.read(accessTokenProvider);
      await widget.ping(url, token: token);
      // дошёл HTTP-ответ (любой статус) = сервер жив; фаза error у
      // синхронизатора при этом остаётся видна текстом в самой строке
      if (mounted) setState(() => _server = _Server.green);
    } catch (_) {
      if (mounted) setState(() => _server = _Server.red);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final notes = ref.watch(notesProvider.select((s) => s.allCount));
    final bytes = ref.watch(notesProvider.select((s) => s.allBytes));
    final sync = ref.watch(syncStatusProvider).valueOrNull ??
        const SyncStatus();
    // airplane mode перекрашивает сферу немедленно, даже между пингами
    final server = _lastWasNone ? _Server.gray : _server;
    // UI/UX Pro Max рой (v1.8.1): raw Colors.green/grey failed 3:1 non-text
    // on the light canvas (2.6–2.8:1). Semantic pairs per brightness; the
    // phase text next to the dot remains the non-color cue.
    final darkScheme = Theme.of(context).brightness == Brightness.dark;
    final color = switch (server) {
      _Server.green =>
        darkScheme ? const Color(0xFF4CAF50) : const Color(0xFF2E7D32),
      _Server.red => cs.error,
      _Server.gray => cs.onSurfaceVariant,
    };
    final tip = switch (server) {
      _Server.green => 'сервер доступен',
      _Server.red => 'сервер недоступен',
      _Server.gray => 'нет сети',
    };
    final phase = switch (sync.phase) {
      'syncing' => 'синхронизация…',
      'offline' => 'офлайн',
      'local' => 'локальный режим — без сервера',
      'error' => 'ошибка синхронизации',
      'no-session' => 'нет сессии',
      _ => sync.dirtyCount > 0
          ? 'ждёт отправки: ${sync.dirtyCount}'
          : 'синхронизировано',
    };
    return Material(
      key: const Key('sync-status-bar'),
      color: cs.surfaceContainerLow,
      child: SafeArea(
        top: false,
        child: InkWell(
          onTap: _probe,
          child: SizedBox(
            // UI/UX Pro Max рой: 44dp hit area (visual density unchanged —
            // text centers inside), 8dp grid instead of 7.
            height: 44,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Tooltip(
                    message: tip,
                    child: Icon(Icons.circle, size: 12, color: color),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '$notes ${_plural(notes)} · ${formatBytes(bytes)} · $phase',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static String _plural(int n) {
    final m = n % 10, h = n % 100;
    if (m == 1 && h != 11) return 'заметка';
    if (m >= 2 && m <= 4 && (h < 12 || h > 14)) return 'заметки';
    return 'заметок';
  }
}
