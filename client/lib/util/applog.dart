/// Полевой журнал всех процессов приложения (v1.3).
///
/// Кольцевой буфер в памяти (последние [_cap] строк) + best-effort копия на
/// диск. НИКОГДА не пишет секреты: вызывающие передают только категории и
/// человекочитаемые события (коды ошибок, счётчики, фазы) — токены, пароли,
/// ключи и текст заметок в журнал не попадают по построению (логируем только
/// то, что явно вызвали).
library;

import 'dart:collection';

import 'package:flutter/services.dart';

class LogLine {
  final DateTime at;
  final String tag; // sync | auth | lock | biometric | migration | import | wipe | net | kit | app
  final String message;
  const LogLine(this.at, this.tag, this.message);

  String format() =>
      '${at.toIso8601String()} [$tag] $message';
}

class AppLog {
  AppLog._();

  static const int _cap = 2000;
  static final Queue<LogLine> _lines = Queue<LogLine>();
  static final List<void Function()> _listeners = [];

  /// Ошибка/исключение: tag + текст + короткий стектрейс (первые кадры,
  /// без секретов — стектрейсы не содержат содержимого заметок).
  static void e(String tag, Object error, [StackTrace? st]) {
    final msg = StringBuffer('ERROR: $error');
    if (st != null) {
      final frames = st.toString().trimRight().split('\n')
          .where((l) => l.trim().startsWith('#'))
          .take(8)
          .join(' | ');
      if (frames.isNotEmpty) msg.write('\n$frames');
    }
    _lines.addLast(LogLine(DateTime.now(), tag, msg.toString()));
    while (_lines.length > _cap) {
      _lines.removeFirst();
    }
    for (final l in List.of(_listeners)) {
      l();
    }
  }

  /// Записать событие. [tag] — подсистема, [message] — без секретов.
  static void i(String tag, String message) {
    _lines.addLast(LogLine(DateTime.now(), tag, message));
    while (_lines.length > _cap) {
      _lines.removeFirst();
    }
    for (final l in List.of(_listeners)) {
      l();
    }
  }

  /// Снимок всех строк (новые внизу), для экрана и сохранения.
  static List<String> snapshot() => _lines.map((l) => l.format()).toList();

  static String dump() => snapshot().join('\n');

  // ---------- v1.9.14: файловый журнал в Downloads ----------
  static MethodChannel? _ch; // 'pn/log', ставится из main()
  static String? lastFilePath;

  /// Подключает native-канал и включает запись дамп-файла на диск.
  static void attachDiskWriter(MethodChannel channel) {
    _ch = channel;
    addListener(scheduleDump);
    // сразу один дамп: даже без событий журнал должен появиться в Downloads
    scheduleDump();
  }

  static int _dumpQueued = 0;

  /// Не чаще раза в минуту пишем весь буфер в файл (best-effort).
  static void scheduleDump() {
    if (_ch == null) return;
    if (_dumpQueued > 0) return;
    _dumpQueued = 1;
    Future.delayed(const Duration(seconds: 20), () async {
      _dumpQueued = 0;
      try {
        lastFilePath =
            await _ch!.invokeMethod('writeLog', {'text': dump()});
      } catch (_) {/* нет канала/pinned-плагина — журнал остаётся в памяти */}
    });
  }

  /// Прикладные ошибки в native-журнал (для посмертного разбора).
  static Future<String?> flushCrashLog(String text) async {
    try {
      return await _ch?.invokeMethod('writeCrash', {'text': text});
    } catch (_) {
      return null;
    }
  }

  /// Native-краш-файлы с прошлых запусков (из внутреннего кэша) —
  /// поднимаем их в буфер, чтобы увидеть на экране «Журнал».
  static Future<void> importNativeCrashes() async {
    try {
      final list = await _ch?.invokeMethod<List<Object?>>('listCrashes');
      if (list == null || list.isEmpty) return;
      for (final raw in list) {
        final s = raw.toString();
        if (s.isEmpty) continue;
        _lines.addLast(LogLine(
            DateTime.now(), 'crash', 'native-краш: ${_trimTail(s)}'));
      }
    } catch (_) {}
  }

  static String _trimTail(String s) =>
      s.length <= 2000 ? s : '…${s.substring(s.length - 2000)}';

  static void clear() {
    _lines.clear();
    for (final l in List.of(_listeners)) {
      l();
    }
  }

  /// Подписка на изменения (для LiveList экрана журнала).
  static void addListener(void Function() cb) => _listeners.add(cb);
  static void removeListener(void Function() cb) => _listeners.remove(cb);
}
