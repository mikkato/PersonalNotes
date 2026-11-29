/// v1.2 ФИЧА 3: «Проверить соединение» — один GET /api/sync/changes без
/// авторизации. Сервер на 401 отвечает JSON — это DOСТУПЕН (просто нужен
/// вход), поэтому 401 = успех. HttpClient инъективный для тестов.
library;

import 'dart:convert';
import 'dart:io';

/// GET $url/api/sync/changes (timeout 8s) → (ms, status). Бросает
/// SocketException/TimeoutException и т.п. при недоступности — маппится
/// через userError() в UI.
Future<({int ms, int status})> pingServer(String url,
    {HttpClient? client}) async {
  final http = client ?? HttpClient();
  final sw = Stopwatch()..start();
  try {
    final req = await http
        .getUrl(Uri.parse('$url/api/sync/changes'))
        .timeout(const Duration(seconds: 8));
    final resp = await req.close().timeout(const Duration(seconds: 8));
    // тело вычитываем и игнорируем (keep-alive); считаем только статус+мс
    await utf8.decoder.bind(resp).join();
    sw.stop();
    return (ms: sw.elapsedMilliseconds, status: resp.statusCode);
  } finally {
    // локально созданный клиент закрываем; инъективный — живёт у вызывающего
    if (client == null) http.close(force: true);
  }
}
