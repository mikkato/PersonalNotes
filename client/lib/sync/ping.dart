/// v1.2 ФИЧА 3 / v1.3: «Проверить соединение» — GET /api/sync/changes.
/// Если есть живой токен — шлём Authorization: честный ответ «сессия активна,
/// синхронизация возможна». Без токена 401 = сервер доступен, но сессии нет.
/// HttpClient инъективный для тестов.
library;

import 'dart:convert';
import 'dart:io';

/// GET $url/api/sync/changes (timeout 8s) → (ms, status). Бросает
/// SocketException/TimeoutException и т.п. при недоступности — маппится
/// через userError() в UI. [token] — необязательный access-токен.
Future<({int ms, int status})> pingServer(String url,
    {HttpClient? client, String? token}) async {
  final http = client ?? HttpClient();
  final sw = Stopwatch()..start();
  try {
    final req = await http
        .getUrl(Uri.parse('$url/api/sync/changes'))
        .timeout(const Duration(seconds: 8));
    if (token != null && token.isNotEmpty) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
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
