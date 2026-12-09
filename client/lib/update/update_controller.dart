import 'dart:io';

import 'package:flutter/foundation.dart';

import '../util/applog.dart';
import 'update_service.dart';

/// v1.9.21: фоновый режим обновления.
///
/// Раньше весь цикл (проверка → скачка → установщик) жил в State плитки
/// настроек: уход с экрана убивал UI-отображение, а возврат предлагал
/// «Проверить» заново — скачка начиналась с нуля. Теперь процесс ведёт
/// синглтон-контроллер: скачка продолжается без экрана, прогресс читается
/// откуда угодно, повторный тап не дублирует работу, а уже докачанный
/// APK (sha256 совпал) сразу уходит в установщик.
class UpdateController extends ChangeNotifier {
  UpdateController({UpdateService? service})
      : _svcOverride = service;

  static final UpdateController instance = UpdateController._auto();
  UpdateController._auto() : _svcOverride = null;

  final UpdateService? _svcOverride;
  UpdateService get _svc => _svcOverride ?? UpdateService();

  bool _busy = false;
  bool get busy => _busy;
  String _status = 'проверка по нажатию';
  String get status => _status;
  double? _progress; // null = не качаем, -1 = неизвестно
  double? get progress => _progress;

  /// Запущенный цикл; повторный вызов ждёт его, а не стартует заново.
  Future<void>? _inflight;

  Future<void> run() {
    final f = _inflight;
    if (f != null) return f; // уже идёт — просто подключились
    final fut = _run();
    _inflight = fut;
    fut.whenComplete(() => _inflight = null);
    return fut;
  }

  Future<void> _run() async {
    _busy = true;
    _status = 'Проверяю обновления…';
    _progress = null;
    notifyListeners();
    try {
      final info = await _svc.check();
      if (info == null) {
        final v = await UpdateService.currentVersion();
        _busy = false;
        _status = 'Уже последняя версия ($v)';
        notifyListeners();
        return;
      }
      _status = 'Скачиваю ${info.version}…';
      _progress = 0;
      notifyListeners();
      final apk = await _svc.download(info, onProgress: (p) {
        _progress = p;
        notifyListeners();
      });
      // докачали — установщик открываем сами: экран может быть закрыт,
      // процедура не должна от этого зависеть
      _status = 'Открываю установщик…';
      _progress = null;
      notifyListeners();
      await UpdateService.install(apk);
      _busy = false;
      _status = 'Подтверди установку в системном окне — '
          'после неё приложение запустится уже новой версией';
      notifyListeners();
    } catch (e) {
      AppLog.e('update', e);
      _busy = false;
      _progress = null;
      final s = e.toString();
      _status = (s.contains('SocketException') || s.contains('Connection'))
          ? 'Нет связи с GitHub'
          : 'Сбой: смотри Журнал';
      notifyListeners();
    }
  }
}
