import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../../sync/counting_transport.dart' show formatBytes;
import '../../update/update_service.dart';
import '../../util/applog.dart';

/// v1.6 «О программе»: сведения о приложении, ресурсах устройства.
/// v1.8.1: обновление полностью в приложении — «Проверить обновление» →
/// «Установить vX» (скачка APK с прогрессом) → системный диалог установки →
/// «Перезапустить» (приложение поднимает себя новой версией). Браузер не
/// используется.
class AboutScreen extends StatefulWidget {
  const AboutScreen({
    super.key,
    this.fetchLatest,
    this.service,
    this.downloadApk,
    this.installer,
  });

  /// инъектируемый fetch последней версии (тесты); по умолчанию — GitHub API.
  /// apkUrl — прямой адрес .apk-ассета релиза ('' если ассета нет).
  final Future<({String tag, String apkUrl, String? sha256})?> Function()?
      fetchLatest;

  /// инъектируемый сервис (тесты) — скачивание APK
  final UpdateService? service;

  /// инъектируемая скачка (тесты): возвращает путь к APK
  final Future<String> Function(UpdateInfo info,
      void Function(double p) onProgress)? downloadApk;

  /// инъектируемый запуск установщика (тесты)
  final Future<void> Function(String apkPath)? installer;

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

const kRepoReleasesLatest =
    'https://github.com/mikkato/PersonalNotes/releases/latest';

Future<({String tag, String apkUrl, String? sha256})?> _githubLatest() async {
  final r = await http.get(
    Uri.parse('https://api.github.com/repos/mikkato/PersonalNotes/releases/latest'),
    headers: const {'Accept': 'application/vnd.github+json'},
  ).timeout(const Duration(seconds: 10));
  if (r.statusCode != 200) return null;
  final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
  final tag = j['tag_name'] as String?;
  if (tag == null) return null;
  var apk = '';
  for (final a in (j['assets'] as List? ?? const [])) {
    if ((a['name'] as String? ?? '').endsWith('.apk')) {
      apk = a['browser_download_url'] as String? ?? '';
      break;
    }
  }
  // RE2026 H8: sha256 из тела релиза — download() сверит контрольную сумму.
  final sha = RegExp(r'sha256:\s*([0-9a-fA-F]{64})')
      .firstMatch(j['body'] as String? ?? '')
      ?.group(1)
      ?.toLowerCase();
  return (tag: tag, apkUrl: apk, sha256: sha);
}

/// «v1.5.0» -> (1,5,0, build=0). Не-числовые хвосты отбрасываются.
({int a, int b, int c, int build}) _parseTag(String tag) {
  final m = RegExp(r'v?(\d+)\.(\d+)\.(\d+)(?:\+(\d+))?').firstMatch(tag);
  if (m == null) return (a: 0, b: 0, c: 0, build: 0);
  return (
    a: int.parse(m.group(1)!),
    b: int.parse(m.group(2)!),
    c: int.parse(m.group(3)!),
    build: int.tryParse(m.group(4) ?? '') ?? 0,
  );
}

bool _isNewer(String latest, String currentTag) {
  final l = _parseTag(latest), c = _parseTag(currentTag);
  if (l.a != c.a) return l.a > c.a;
  if (l.b != c.b) return l.b > c.b;
  if (l.c != c.c) return l.c > c.c;
  return l.build > c.build;
}

class _AboutScreenState extends State<AboutScreen> {
  final _device = const MethodChannel('pn/device');
  Map<String, dynamic>? _info;
  String? _error;
  bool _checking = false;
  // v1.8.1: stages — null = обновлений нет; UpdateInfo = доступно (кнопка
  // «Установить»); скачался apkPath (кнопка «Установить» уже ведёт в
  // установщик); installed = ждём «Перезапустить».
  UpdateInfo? _update;
  String? _apkPath;
  double? _progress; // 0..1, null = не качаем
  bool _installing = false;
  bool _installed = false;
  String? _checkNote;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final info =
          await _device.invokeMethod<Map<dynamic, dynamic>>('deviceInfo');
      if (mounted) setState(() => _info = info?.cast<String, dynamic>());
    } catch (e) {
      if (mounted) setState(() => _error = 'нет данных устройства ($e)');
    }
  }

  Future<void> _checkUpdate() async {
    setState(() {
      _checking = true;
      _checkNote = null;
    });
    try {
      final r = await (widget.fetchLatest ?? _githubLatest)();
      if (!mounted) return;
      if (r == null) {
        setState(() {
          _checking = false;
          _checkNote = 'не удалось получить данные с GitHub';
        });
        return;
      }
      final cur = 'v${_info?['appVersion'] ?? '1.5.0'}'
          '+${_info?['appBuild'] ?? 0}';
      // тег GitHub обычно без build (v1.6.0): сравниваем release-часть,
      // build учитываем только если тег тоже с build
      final l = _parseTag(r.tag), c = _parseTag(cur);
      final newer = l.build > 0
          ? _isNewer(r.tag, cur)
          : (l.a > c.a ||
              (l.a == c.a &&
                  (l.b > c.b || (l.b == c.b && l.c > c.c))));
      if (newer) {
        // APK-ассет берём из того же ответа — второго запроса нет
        setState(() {
          _checking = false;
          _update = r.apkUrl.isEmpty
              ? null
              : UpdateInfo(r.tag, r.apkUrl, 0, r.sha256);
          _checkNote =
              r.apkUrl.isEmpty ? 'на релизе нет APK-файла' : null;
          _apkPath = null;
          _installed = false;
          _progress = null;
        });
      } else {
        setState(() {
          _checking = false;
          _update = null;
          _checkNote = 'вы уже на последней версии';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _checking = false;
          _checkNote = 'нет связи с GitHub';
        });
      }
    }
  }

  /// «Установить»: скачать APK (прогресс) и открыть системный установщик.
  /// После подтверждения установки система сама завершит процесс — кнопка
  /// меняется на «Перезапустить», чтобы вернуться в уже новую версию.
  Future<void> _install() async {
    final info = _update;
    if (info == null || _installing) return;
    setState(() {
      _installing = true;
      _progress = 0;
      _checkNote = null;
    });
    try {
      final Future<String> Function(UpdateInfo, void Function(double)) dl =
          widget.downloadApk ??
              (i, onProgress) async =>
                  (await (widget.service ?? UpdateService())
                          .download(i, onProgress: onProgress))
                      .path;
      final path = _apkPath ?? await dl(info, (p) {
        if (mounted) setState(() => _progress = p);
      });
      if (!mounted) return;
      setState(() {
        _apkPath = path;
        _progress = null;
      });
      await (widget.installer ??
          (p) => UpdateService.install(File(p)))(path);
      if (!mounted) return;
      setState(() {
        _installing = false;
        _installed = true;
        _checkNote =
            'подтвердите установку в системном окне, затем нажмите «Перезапустить»';
      });
    } catch (e) {
      AppLog.e('update', e);
      if (!mounted) return;
      setState(() {
        _installing = false;
        _progress = null;
        final s = e.toString();
        _checkNote = (s.contains('SocketException') || s.contains('Connection'))
            ? 'нет связи с GitHub'
            : 'сбой обновления — смотри Журнал';
      });
    }
  }

  Future<void> _restart() async {
    try {
      await _device.invokeMethod<bool>('restart');
    } catch (e) {
      AppLog.e('update', e);
      if (mounted) {
        setState(() => _checkNote = 'перезапусти приложение вручную');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    String? gb(int? b) => b == null ? null : formatBytes(b);
    return Scaffold(
      appBar: AppBar(title: const Text('О программе')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Center(
              // v1.9.15: актуальный launcher-лого вместо стоковой иконки
              child: Image.asset('assets/logo/app_logo.png',
                  key: const Key('about-logo'),
                  width: 72,
                  height: 72,
                  errorBuilder: (_, __, ___) => Icon(Icons.edit_note,
                      size: 64, color: Theme.of(context).colorScheme.primary))),
          const SizedBox(height: 8),
          Center(
            child: Text('Заметки (PersonalNotes)',
                style: Theme.of(context).textTheme.titleLarge),
          ),
          Center(
            child: Text(
              'версия ${info?['appVersion'] ?? '1.5.0'}'
              ' (${info?['appBuild'] ?? 7})',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
          const SizedBox(height: 4),
          const Center(
              child: Text('Сквозное шифрование E2EE · открытый код',
                  style: TextStyle(fontSize: 12))),
          const SizedBox(height: 24),
          const Text('Ресурсы устройства',
              style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          if (_error != null && info == null)
            Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error))
          else if (info == null)
            const LinearProgressIndicator()
          else ...[
            _row('Устройство', '${info['model']}'),
            _row('Android', '${info['android']} (API ${info['sdk']})'),
            _row('Память (ОЗУ)',
                '${gb(info['ramAvail'])} свободно из ${gb(info['ramTotal'])}'),
            _row('Накопитель',
                '${gb(info['diskFree'])} свободно из ${gb(info['diskTotal'])}'),
            if ((info['battery'] as num? ?? -1) >= 0)
              _row('Батарея', '${info['battery']}%'),
          ],
          const SizedBox(height: 24),
          const Text('Ресурсы', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          _linkRow('Домашняя страница / репозиторий',
              'github.com/mikkato/PersonalNotes',
              'https://github.com/mikkato/PersonalNotes'),
          const SizedBox(height: 24),
          Center(
            child: _installed
                ? FilledButton.icon(
                    key: const Key('about-restart'),
                    icon: const Icon(Icons.restart_alt),
                    label: const Text('Перезапустить'),
                    onPressed: _restart,
                  )
                : _update != null
                    ? FilledButton.icon(
                        key: const Key('about-update-now'),
                        icon: _installing
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.system_update),
                        label: Text(_installing
                            ? (_progress != null && _progress! >= 0
                                ? 'Скачиваю ${(_progress! * 100).round()}%'
                                : 'Открываю установщик…')
                            : 'Установить ${_update!.version}'),
                        onPressed: _installing ? null : _install,
                      )
                    : OutlinedButton.icon(
                        key: const Key('about-check-update'),
                        icon: _checking
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.refresh),
                        label: Text(_checking
                            ? 'Проверяю…'
                            : 'Проверить обновление'),
                        onPressed: _checking ? null : _checkUpdate,
                      ),
          ),
          if (_installing && _progress != null && _progress! >= 0)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                    value: _progress,
                    key: const Key('about-update-progress'),
                    minHeight: 3),
              ),
            ),
          if (_checkNote != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Center(
                  child: Text(_checkNote!,
                      key: const Key('about-check-note'),
                      style: const TextStyle(fontSize: 12))),
            ),
          if (_update != null && !_installed)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Center(
                child: Text('Доступно новое обновление',
                    key: const Key('about-update-available'),
                    style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12)),
              ),
            ),
          const SizedBox(height: 32),
          Center(
            child: Text('© 2026 М. Е. Толмачёв',
                style: TextStyle(
                    fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ),
        ],
      ),
    );
  }

  Widget _row(String k, String v) => Padding(
        // UI/UX Pro Max рой: подписи строк — токен onSurfaceVariant
        // (Colors.grey давал 2.5:1 в светлой теме)
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
                width: 150,
                child: Text(k,
                    style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant))),
            Expanded(child: Text(v)),
          ],
        ),
      );

  Widget _linkRow(String k, String label, String url) => InkWell(
        onTap: () async {
          // ссылки-ресурсы — по-прежнему через браузер (это не обновление)
          try {
            await _device.invokeMethod<bool>('openUrl', {'url': url});
          } catch (_) {}
        },
        child: Padding(
          // UI/UX Pro Max рой: хит-зона 44dp + семантические токены
          // (Colors.grey/blue проваливали WCAG в светлой теме)
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(children: [
            SizedBox(
                width: 150,
                child: Text(k,
                    style: TextStyle(
                        color: Theme.of(context)
                            .colorScheme
                            .onSurfaceVariant))),
            Expanded(
                child: Text(label,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.primary))),
            Icon(Icons.open_in_new,
                size: 14, color: Theme.of(context).colorScheme.onSurfaceVariant),
          ]),
        ),
      );
}
