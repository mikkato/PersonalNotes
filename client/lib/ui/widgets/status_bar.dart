import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../../sync/counting_transport.dart' show formatBytes;
import '../../sync/orchestrator.dart';

/// v1.4.1 → disk revision: строка статуса внизу главного экрана —
/// «N заметок · размер · статус синхронизации» + сфера «Диск»:
///  • зелёная — последний цикл синка с Диском прошёл успешно;
///  • красная — есть сеть, но ошибка синхронизации/диска;
///  • серая — сети нет вовсе (airplane mode) либо ещё не было успешного
///    цикла.
/// Пингов нет: состояние Диска берётся из фазы SyncOrchestrator
/// (последний успешный sync), Connectivity — только для airplane-серой.
class SyncStatusBar extends ConsumerStatefulWidget {
  const SyncStatusBar({super.key, this.connectivity});
  /// инъектируемый connectivity (тесты); по умолчанию — плагин
  final Future<List<ConnectivityResult>> Function()? connectivity;

  @override
  ConsumerState<SyncStatusBar> createState() => _SyncStatusBarState();
}

enum _Disk { gray, green, red }

class _SyncStatusBarState extends ConsumerState<SyncStatusBar>
    with WidgetsBindingObserver {
  StreamSubscription<List<ConnectivityResult>>? _sub;
  bool _lastWasNone = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startWatching();
    _probe();
  }

  void _startWatching() {
    // плагин живёт только на Android — на тест-хостах стрима нет
    if (!mounted) return;
    try {
      _sub = Connectivity().onConnectivityChanged.listen((r) {
        if (!mounted) return;
        setState(() {
          _lastWasNone =
              r.isEmpty || r.every((e) => e == ConnectivityResult.none);
        });
      });
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _probe();
  }

  Future<void> _probe() async {
    if (!mounted) return;
    List<ConnectivityResult> conn = const [];
    try {
      conn = await (widget.connectivity ??
              (() => Connectivity().checkConnectivity()))();
    } catch (_) {
      // нет плагина (тесты) — судим только по фазе синхронизации
    }
    final none =
        conn.isNotEmpty && conn.every((e) => e == ConnectivityResult.none);
    if (mounted) setState(() => _lastWasNone = none);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final notes = ref.watch(notesProvider.select((s) => s.allCount));
    final bytes = ref.watch(notesProvider.select((s) => s.allBytes));
    final sync = ref.watch(syncStatusProvider).valueOrNull ??
        const SyncStatus();
    // airplane mode перекрашивает сферу немедленно; локальный режим — серая
    final localMode = sync.phase == 'local';
    final _Disk disk;
    if (_lastWasNone || localMode) {
      disk = _Disk.gray;
    } else if (sync.phase == 'error') {
      // красная = ошибка синка/диска
      disk = _Disk.red;
    } else if (sync.lastSyncAt != null) {
      // зелёная = был успешный цикл
      disk = _Disk.green;
    } else {
      // ещё ни разу не синхронизировали
      disk = _Disk.gray;
    }
    // UI/UX Pro Max рой (v1.8.1): raw Colors.green/grey failed 3:1 non-text
    // on the light canvas (2.6–2.8:1). Semantic pairs per brightness; the
    // phase text next to the dot remains the non-color cue.
    final darkScheme = Theme.of(context).brightness == Brightness.dark;
    final color = switch (disk) {
      _Disk.green =>
        darkScheme ? const Color(0xFF4CAF50) : const Color(0xFF2E7D32),
      _Disk.red => cs.error,
      _Disk.gray => cs.onSurfaceVariant,
    };
    final tip = switch (disk) {
      _Disk.green => sync.lastSyncAt == null
          ? 'Яндекс.Диск'
          : 'Яндекс.Диск: синхронизация в ${_hhmm(sync.lastSyncAt!)}',
      _Disk.red => sync.error == 'unauthorized'
          ? 'Яндекс.Диск: токен недействителен — обновите в настройках'
          : 'Яндекс.Диск: ошибка синхронизации',
      _Disk.gray => _lastWasNone ? 'нет сети' : 'ещё не синхронизировано',
    };
    final phase = switch (sync.phase) {
      'syncing' => 'синхронизация…',
      'offline' => 'офлайн',
      'local' => 'локальный режим — без диска',
      'error' => sync.error == 'unauthorized'
          ? 'проверьте токен Яндекс.Диска'
          : 'ошибка синхронизации',
      _ => sync.error == 'lost_update'
          ? 'Диск изменился — повторим'
          : sync.error == 'disk_not_configured'
              ? 'диск не настроен'
              : sync.dirtyCount > 0
                  ? 'ждёт отправки: ${sync.dirtyCount}'
                  : 'синхронизировано',
    };
    return Material(
      key: const Key('sync-status-bar'),
      color: cs.surfaceContainerLow,
      child: SafeArea(
        top: false,
        child: InkWell(
          onTap: () => ref.read(orchestratorProvider).syncNow(),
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

  static String _hhmm(DateTime t) {
    final l = t.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(l.hour)}:${two(l.minute)}';
  }

  static String _plural(int n) {
    final m = n % 10, h = n % 100;
    if (m == 1 && h != 11) return 'заметка';
    if (m >= 2 && m <= 4 && (h < 12 || h > 14)) return 'заметки';
    return 'заметок';
  }
}
