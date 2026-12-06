// v1.9.1 regression: URL сборки транспорта (live-баг: '/v1/disk' +
// 'resources' без слэша давал 404 на первом же синке приложения).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/sync/yadisk_transport.dart';

class _FakeHttpOverrides extends HttpOverrides {
  final List<String> requests = [];
  int status = 500;
  String body = '{"error":"boom"}';

  @override
  HttpClient createHttpClient(SecurityContext? context) => _FakeClient(this);
}

class _FakeClient extends Fake implements HttpClient {
  final _FakeHttpOverrides o;
  _FakeClient(this.o);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    o.requests.add('$method $url');
    return _FakeRequest(o);
  }

  @override
  void close({bool force = false}) {}
}

class _FakeRequest extends Fake implements HttpClientRequest {
  final _FakeHttpOverrides o;
  _FakeRequest(this.o);

  @override
  HttpHeaders get headers => _FakeHeaders();

  @override
  set followRedirects(bool v) {}

  @override
  set maxRedirects(int v) {}

  @override
  void add(List<int> data) {}

  @override
  Future<HttpClientResponse> close() async => _FakeResponse(o);
}

class _FakeHeaders extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  set contentType(ContentType? _) {}
}

class _FakeResponse extends Fake implements HttpClientResponse {
  final _FakeHttpOverrides o;
  _FakeResponse(this.o);

  @override
  int get statusCode => o.status;

  @override
  Stream<S> transform<S>(StreamTransformer<List<int>, S> transformer) =>
      Stream<List<int>>.value(utf8.encode(o.body)).transform(transformer);

  @override
  StreamSubscription<List<int>> listen(void Function(List<int> event)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      Stream<List<int>>.value(utf8.encode(o.body)).listen(onData,
          onError: onError, onDone: onDone, cancelOnError: cancelOnError);
}

void main() {
  test('api URL: /v1/disk/resources, path в query (не /v1/diskresources)',
      () async {
    final overrides = _FakeHttpOverrides();
    HttpOverrides.global = overrides;
    final t = YandexDiskTransport(token: 'T', path: 'app:/PersonalNotes.pnote');
    overrides.status = 500;
    await expectLater(t.sha(), throwsA(isA<DiskApiError>()));
    final uri = Uri.parse(overrides.requests.last.replaceFirst('GET ', ''));
    expect(uri.path, '/v1/disk/resources');
    expect(uri.queryParameters['path'], 'app:/PersonalNotes.pnote');
  });

  test('meta 404 -> sha() null (первый запуск, файла ещё нет)', () async {
    final overrides = _FakeHttpOverrides();
    HttpOverrides.global = overrides;
    final t = YandexDiskTransport(token: 'T', path: 'app:/PersonalNotes.pnote');
    overrides.status = 404;
    expect(await t.sha(), isNull);
  });
}
