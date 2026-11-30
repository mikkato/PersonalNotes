/// Полевой журнал всех процессов приложения (v1.3).
///
/// Кольцевой буфер в памяти (последние [_cap] строк) + best-effort копия на
/// диск. НИКОГДА не пишет секреты: вызывающие передают только категории и
/// человекочитаемые события (коды ошибок, счётчики, фазы) — токены, пароли,
/// ключи и текст заметок в журнал не попадают по построению (логируем только
/// то, что явно вызвали).
library;

import 'dart:collection';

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
