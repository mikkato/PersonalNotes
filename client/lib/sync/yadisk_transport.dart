/// Thin Yandex Disk transport for the E2EE container (pncore DiskTransport).
///
/// Contract (docs/disk-sync-revision.md):
///  • GET  /v1/disk/resources?path=X           → meta; custom_properties.pnsha
///    is the cached ciphertext sha256 (sha() cheap path; fallback = download
///    and hash).
///  • GET  /v1/disk/resources/download?path=X  → {href} → GET href = bytes.
///  • GET  /v1/disk/resources/upload?path=X&overwrite=true → {href} → PUT
///    bytes on the one-time href.
///  • Authorization: OAuth <token> on every API call (the pre-authorized
///    one-time hrefs are fetched as-is).
/// Errors: 401/403 → [DiskAuthError] (re-authorize the OAuth token); other
/// HTTP statuses → [DiskApiError]; socket-level failures → core.TransportError
/// (the orchestrator classifies those as offline).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;
import 'package:pncore/pncore.dart' as core;

const String yandexApiBase = 'https://cloud-api.yandex.net/v1/disk';
// app:/ (со слэшем) — папка приложения, авто-создаётся в «Приложения/<app>»
// (docs concepts/app-folders); без слэша API отвечает DiskPathFormatError.
const String defaultDiskPath = 'app:/PersonalNotes.pnote';

/// OAuth rejected (401/403) — the token must be replaced. Deliberately NOT a
/// TransportError: pncore's sync() folds TransportError into
/// {'network_error': true}; an auth failure must reach the caller instead
/// (lock / re-authorization flow).
class DiskAuthError implements Exception {
  final int statusCode;
  DiskAuthError(this.statusCode);
  @override
  String toString() => 'DiskAuthError($statusCode)';
}

/// Any other non-success HTTP answer from the Disk API.
class DiskApiError implements Exception {
  final int statusCode;
  final String message;
  DiskApiError(this.statusCode, [this.message = '']);
  @override
  String toString() => 'DiskApiError($statusCode): $message';
}

class YandexDiskTransport implements core.DiskTransport {
  final String token;
  final String path;
  final HttpClient _client;

  YandexDiskTransport({required this.token, this.path = defaultDiskPath,
      HttpClient? client})
      : _client = client ?? HttpClient();

  Uri _api(String method, [Map<String, String> query = const {}]) =>
      Uri.parse('$yandexApiBase/$method').replace(queryParameters: {
        'path': path,
        ...query,
      });

  Future<({int status, Map<String, dynamic> json})> _apiJson(
      String method, Uri uri,
      {bool notFoundIsNull = false}) async {
    HttpClientResponse resp;
    try {
      final req = await _clientUrl('GET', uri);
      req.headers.set(HttpHeaders.authorizationHeader, 'OAuth $token');
      resp = await req.close().timeout(const Duration(seconds: 30));
    } on SocketException {
      rethrow; // classified offline by the orchestrator
    } on TimeoutException {
      rethrow;
    }
    final body = await utf8.decoder.bind(resp).join();
    Map<String, dynamic> json = const {};
    if (body.isNotEmpty) {
      try {
        json = jsonDecode(body) as Map<String, dynamic>;
      } catch (_) {}
    }
    if (resp.statusCode == 404 && notFoundIsNull) {
      return (status: 404, json: const <String, dynamic>{});
    }
    _check(resp.statusCode, json);
    return (status: resp.statusCode, json: json);
  }

  Future<HttpClientRequest> _clientUrl(String method, Uri uri) =>
      _client.openUrl(method, uri).timeout(const Duration(seconds: 30));

  void _check(int status, [Object? body]) {
    if (status >= 200 && status < 300) return;
    if (status == 401 || status == 403) throw DiskAuthError(status);
    throw DiskApiError(status, '$body');
  }

  Future<Map<String, dynamic>?> _meta() async {
    final r = await _apiJson('resources', _api('resources'),
        notFoundIsNull: true);
    if (r.status == 404) return null;
    return r.json;
  }

  @override
  Future<Uint8List?> get() async {
    final meta = await _meta();
    if (meta == null) return null;
    // contents are fetched via /resources/download -> one-time href
    final r = await _apiJson('resources/download',
        _api('resources/download'));
    final href = r.json['href'] as String? ?? '';
    if (href.isEmpty) {
      throw DiskApiError(200, 'download: missing href');
    }
    final req = await _clientUrl('GET', Uri.parse(href));
    // href 302-редиректит на mds.storage.yandex.net (live-тест 2026-12-06)
    req.followRedirects = true;
    req.maxRedirects = 5;
    final resp = await req.close().timeout(const Duration(seconds: 60));
    _check(resp.statusCode);
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  @override
  Future<void> put(Uint8List data) async {
    final r = await _apiJson(
        'resources/upload', _api('resources/upload', {'overwrite': 'true'}));
    final href = r.json['href'] as String?;
    if (href == null || href.isEmpty) {
      throw DiskApiError(200, 'upload: missing href');
    }
    final req = await _clientUrl('PUT', Uri.parse(href));
    req.followRedirects = true;
    req.maxRedirects = 5;
    req.add(data);
    final resp = await req.close().timeout(const Duration(seconds: 60));
    final body = await utf8.decoder.bind(resp).join();
    _check(resp.statusCode, body);
    // best-effort: cache the ciphertext sha in custom_properties so sha()
    // stays a cheap meta read for every device (Yandex has no ETag we trust).
    // Contract (docs meta-add + live-тест): PATCH /resources/?path= + JSON
    // body {"custom_properties": {...}}; GET с query НЕ работает.
    try {
      final sha = c.sha256.convert(data).toString();
      final uri = Uri.parse('$yandexApiBase/resources/')
          .replace(queryParameters: {'path': path});
      final req = await _clientUrl('PATCH', uri);
      req.headers.set(HttpHeaders.authorizationHeader, 'OAuth $token');
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode({'custom_properties': {'pnsha': sha}})));
      final resp = await req.close().timeout(const Duration(seconds: 30));
      await resp.drain<void>();
    } catch (_) {}
  }

  @override
  Future<String?> sha() async {
    // v1.9.4 (рой): авторитет — ТОЛЬКО download-хеш (контракт
    // docs/yandex-disk-api.md: «sha256 stays authoritative via download»).
    // pnsha в custom_properties устарел: PATCH ставился best-effort и молча
    // терялся, а meta-рид мог отдать старое значение — ядро получало
    // перманентный lost_update (remoteBaseHash из download-хеша никогда не
    // сходил с pnsha), и tombstones/правки не пушились вечно. Контейнер —
    // единицы КБ, download дешевле отладочных «вечных» конфликтов. pnsha
    // по-прежнему пишется в put() для совместимости со старыми сборками.
    final data = await get();
    if (data == null) return null;
    return c.sha256.convert(data).toString();
  }
}
