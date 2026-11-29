/// Prod Transport on `package:http` — thin wrapper, the refresh-401-retry
/// logic lives in the app layer (client/lib/api), pncore stays pure.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'sync.dart';

class HttpTransport implements Transport {
  final String baseUrl;
  final http.Client _client;

  HttpTransport(this.baseUrl, {http.Client? client})
      : _client = client ?? http.Client();

  @override
  Future<Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    var uri = Uri.parse('$baseUrl$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: {...uri.queryParameters, ...query});
    }
    final req = http.Request(method, uri);
    if (headers != null) req.headers.addAll(headers);
    if (jsonBody != null) {
      req.headers['content-type'] = 'application/json';
      req.body = jsonEncode(jsonBody);
    }
    final http.StreamedResponse streamed;
    final http.Response resp;
    try {
      streamed = await _client.send(req);
      resp = await http.Response.fromStream(streamed);
    } on TransportError {
      rethrow;
    } catch (e) {
      // SocketException / ClientException / timeout — сетевой сбой, НЕ
      // HTTP-ответ: нормализуем в TransportError (push вернёт network_error).
      throw TransportError(e);
    }
    dynamic body;
    try {
      body = resp.body.isEmpty ? null : jsonDecode(resp.body);
    } catch (_) {
      body = resp.body;
    }
    return Resp(resp.statusCode, body);
  }

  void close() => _client.close();
}
