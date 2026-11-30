import 'dart:io';

import 'package:flutter/material.dart';

import '../../update/update_service.dart';
import '../../util/applog.dart';

/// v1.7.5 «Обновление»: проверка → скачивание с прогрессом → системный
/// диалог установки → перезапуск. Все шаги — одной процедурой по тапу.
class UpdateTile extends StatefulWidget {
  const UpdateTile({super.key, this.service});

  final UpdateService? service;

  @override
  State<UpdateTile> createState() => _UpdateTileState();
}

class _UpdateTileState extends State<UpdateTile> {
  late final UpdateService _svc = widget.service ?? UpdateService();
  bool _busy = false;
  String _status = 'проверка по нажатию';
  double? _progress; // null = не начинали, -1 = неизвестен

  String _err(Object e) {
    final s = e.toString();
    if (s.contains('SocketException') || s.contains('Connection')) {
      return 'Нет связи с GitHub';
    }
    return 'Сбой: смотри Журнал';
  }

  Future<void> _run() async {
    setState(() {
      _busy = true;
      _status = 'Проверяю обновления…';
      _progress = null;
    });
    try {
      final info = await _svc.check();
      if (!mounted) return;
      if (info == null) {
        final v = await UpdateService.currentVersion();
        if (!mounted) return;
        setState(() {
          _busy = false;
          _status = 'Уже последняя версия ($v)';
        });
        return;
      }
      setState(() {
        _status = 'Скачиваю ${info.version}…';
        _progress = 0;
      });
      final apk = await _svc.download(info, onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      });
      if (!mounted) return;
      setState(() {
        _status = 'Открываю установщик…';
        _progress = null;
      });
      await UpdateService.install(apk);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'Подтверди установку в системном окне — '
            'после неё приложение запустится уже новой версией';
      });
    } catch (e) {
      AppLog.e('update', e);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _progress = null;
        _status = _err(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListTile(
      key: const Key('update-tile'),
      leading: const Icon(Icons.system_update_alt),
      title: const Text('Обновление'),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_status,
              key: const Key('update-status'), style: const TextStyle(fontSize: 12)),
          if (_progress != null && _progress! >= 0)
            LinearProgressIndicator(value: _progress, minHeight: 3),
        ],
      ),
      trailing: _busy
          ? const SizedBox(
              width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
          : TextButton(
              key: const Key('update-run'),
              onPressed: _run,
              child: const Text('Проверить')),
      onTap: _busy ? null : _run,
    );
  }
}
