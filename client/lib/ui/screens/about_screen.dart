import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../../sync/counting_transport.dart' show formatBytes;

/// v1.6 «О программе»: сведения о приложении, ресурсах устройства,
/// проверка обновления на GitHub (mikkato/PersonalNotes) с кнопкой
/// «Проверить обновление» → «Обновить» (открывает страницу релиза).
class AboutScreen extends StatefulWidget {
  const AboutScreen({super.key, this.fetchLatest});

  /// инъектируемый fetch последней версии (тесты); по умолчанию — GitHub API
  final Future<({String tag, String url})?> Function()? fetchLatest;

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

const kRepoReleasesLatest =
    'https://github.com/mikkato/PersonalNotes/releases/latest';

Future<({String tag, String url})?> _githubLatest() async {
  final r = await http.get(
    Uri.parse('https://api.github.com/repos/mikkato/PersonalNotes/releases/latest'),
    headers: const {'Accept': 'application/vnd.github+json'},
  ).timeout(const Duration(seconds: 10));
  if (r.statusCode != 200) return null;
  final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
  final tag = j['tag_name'] as String?;
  final url = j['html_url'] as String? ?? kRepoReleasesLatest;
  if (tag == null) return null;
  return (tag: tag, url: url);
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
  // null = не проверяли; false = обновлений нет; String = url релиза
  String? _updateUrl;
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
        setState(() {
          _checking = false;
          _updateUrl = r.url;
        });
      } else {
        setState(() {
          _checking = false;
          _updateUrl = null;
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

  Future<void> _open(String url) async {
    try {
      final ok = await _device
          .invokeMethod<bool>('openUrl', {'url': url});
      if (ok != true && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Не удалось открыть браузер')));
      }
    } catch (_) {}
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
          const Center(
              child: Icon(Icons.edit_note, size: 64, color: Colors.blue)),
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
            Text(_error!, style: const TextStyle(color: Colors.red))
          else if (info == null)
            const LinearProgressIndicator()
          else ...[
            _row('Устройство', '${info['model']}'),
            _row('Android', '${info['android']} (API ${info['sdk']})'),
            _row('Память (ОЗУ)',
                '${gb(info['ramAvail'])} свободно из ${gb(info['ramTotal'])}'),
            _row('Диск',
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
          _linkRow('Сервер синхронизации', 'jin.mytolm.ru',
              'https://jin.mytolm.ru'),
          const SizedBox(height: 24),
          Center(
            child: _updateUrl != null
                ? FilledButton.icon(
                    key: const Key('about-update-now'),
                    icon: const Icon(Icons.system_update),
                    label: const Text('Обновить'),
                    onPressed: () => _open(_updateUrl!),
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
          if (_checkNote != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Center(
                  child: Text(_checkNote!,
                      key: const Key('about-check-note'),
                      style: const TextStyle(fontSize: 12))),
            ),
          if (_updateUrl != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Center(
                child: Text('Доступно новое обновление',
                    key: const Key('about-update-available'),
                    style: const TextStyle(
                        color: Colors.green,
                        fontWeight: FontWeight.bold,
                        fontSize: 12)),
              ),
            ),
          const SizedBox(height: 32),
          Center(
            child: Text('© 2026 М. Е. Толмачёв',
                style: TextStyle(
                    fontSize: 12, color: Theme.of(context).hintColor)),
          ),
        ],
      ),
    );
  }

  Widget _row(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
                width: 150,
                child: Text(k,
                    style: const TextStyle(color: Colors.grey))),
            Expanded(child: Text(v)),
          ],
        ),
      );

  Widget _linkRow(String k, String label, String url) => InkWell(
        onTap: () => _open(url),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(children: [
            SizedBox(
                width: 150,
                child:
                    Text(k, style: const TextStyle(color: Colors.grey))),
            Expanded(
                child: Text(label,
                    style: const TextStyle(color: Colors.blue))),
            const Icon(Icons.open_in_new, size: 14, color: Colors.grey),
          ]),
        ),
      );
}
