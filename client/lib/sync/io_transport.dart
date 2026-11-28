import 'dart:convert';
import 'dart:io';

import 'package:pncore/pncore.dart' show Resp, Transport;

/// Prod transport: dart:io HttpClient (no TLS-pinning surprises; Dio is used
/// in the app layer with the refresh interceptor, pncore keeps its own
/// transport per design §2.4).
class IoTransport implements Transport {
  final String baseUrl;
  final HttpClient _client;

  IoTransport(this.baseUrl, {HttpClient? client})
      : _client = client ?? HttpClient();

  @override
  Future<Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    var uri = Uri.parse('$baseUrl$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: {...uri.queryParameters, ...query});
    }
    final req = await _client.openUrl(method, uri);
    if (headers != null) {
      headers.forEach((k, v) => req.headers.set(k, v));
    }
    if (jsonBody != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(jsonBody)));
    }
    final resp = await req.close();
    final body = await utf8.decoder.bind(resp).join();
    Object? parsed;
    if (body.isNotEmpty) {
      try {
        parsed = jsonDecode(body);
      } catch (_) {
        parsed = body;
      }
    }
    return Resp(resp.statusCode, parsed);
  }
}
