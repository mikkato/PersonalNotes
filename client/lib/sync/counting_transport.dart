/// v1.2 ФИЧА 4: подсчёт байт синхронизации.
///
/// Считаем НЕ сырые сокеты, а канонические JSON-байты протокола: up =
/// utf8(jsonEncode(jsonBody ?? {})), down = utf8(jsonEncode(resp.json ?? {})).
/// Это детерминированно (не зависит от chunking/TLS/заголовков) и честно
/// пропорционально полезной нагрузке каждого запроса.
library;

import 'dart:convert';

import 'package:pncore/pncore.dart' as core;

class CountingTransport implements core.Transport {
  final core.Transport inner;

  /// байты ПОСЛЕДНЕГО цикла (экземпляр живёт один цикл — фабрика создаёт
  /// новый обёртыватель на каждый _client())
  int up = 0;
  int down = 0;

  /// накопитель за сессию процесса (статика — читает UI в subtitle)
  static int totalUp = 0;
  static int totalDown = 0;

  CountingTransport(this.inner);

  static void resetTotals() {
    totalUp = 0;
    totalDown = 0;
  }

  @override
  Future<core.Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    final u = utf8.encode(jsonEncode(jsonBody ?? const {})).length;
    up += u;
    totalUp += u;
    final resp = await inner.request(method, path,
        headers: headers, jsonBody: jsonBody, query: query);
    final d = utf8.encode(jsonEncode(resp.json ?? const {})).length;
    down += d;
    totalDown += d;
    return resp;
  }
}

/// «512 Б», «1,5 КБ», «2,3 МБ» — одна запятая, русские единицы.
String formatBytes(int n) {
  if (n < 1024) return '$n Б';
  final kb = n / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1).replaceAll('.', ',')} КБ';
  final mb = kb / 1024;
  return '${mb.toStringAsFixed(1).replaceAll('.', ',')} МБ';
}
