/// v1.2 ФИЧА 4: подсчёт байт синхронизации (дисковый вариант).
///
/// Обёртка над core.DiskTransport: up = байты PUT (контейнер), down = байты
/// GET. Детерминированно: контейнер — один blob, размер считается по факту
/// передачи. Статика totalUp/totalDown — накопитель за сессию процесса.
library;

import 'dart:typed_data';

import 'package:pncore/pncore.dart' as core;

class CountingDiskTransport implements core.DiskTransport {
  final core.DiskTransport inner;

  /// байты ПОСЛЕДНЕГО цикла (экземпляр живёт один цикл — фабрика создаёт
  /// новый обёртыватель на каждый _client())
  int up = 0;
  int down = 0;

  /// накопитель за сессию процесса (статика — читает UI в subtitle)
  static int totalUp = 0;
  static int totalDown = 0;

  CountingDiskTransport(this.inner);

  static void resetTotals() {
    totalUp = 0;
    totalDown = 0;
  }

  @override
  Future<Uint8List?> get() async {
    final b = await inner.get();
    if (b != null) {
      down += b.length;
      totalDown += b.length;
    }
    return b;
  }

  @override
  Future<void> put(Uint8List data) async {
    up += data.length;
    totalUp += data.length;
    await inner.put(data);
  }

  @override
  Future<String?> sha() => inner.sha();
}

/// «512 Б», «1,5 КБ», «2,3 МБ» — одна запятая, русские единицы.
String formatBytes(int n) {
  if (n < 1024) return '$n Б';
  final kb = n / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1).replaceAll('.', ',')} КБ';
  final mb = kb / 1024;
  return '${mb.toStringAsFixed(1).replaceAll('.', ',')} МБ';
}
