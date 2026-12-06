/// MAJOR (UX-1): userError() maps raw exceptions to friendly RU strings.
library;

import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/sync/yadisk_transport.dart';
import 'package:personalnotes/ui/user_error.dart';

void main() {
  DioException dioError(DioExceptionType type, {int? status}) => DioException(
      type: type,
      requestOptions: RequestOptions(path: '/x'),
      response: status == null
          ? null
          : Response(requestOptions: RequestOptions(path: '/x'), statusCode: status));

  test('Dio transport failures -> «Сервер недоступен, проверьте сеть»', () {
    expect(userError(dioError(DioExceptionType.connectionError)),
        kNetworkError);
    expect(userError(dioError(DioExceptionType.connectionTimeout)),
        kNetworkError);
    expect(userError(dioError(DioExceptionType.receiveTimeout)),
        kNetworkError);
    expect(userError(const SocketException('no route to host')),
        kNetworkError);
  });

  test('диск-ошибки: 401/403 OAuth -> переавторизация, 429 -> rate-limit', () {
    expect(userError(DiskAuthError(401)), kSessionExpired);
    expect(userError(DiskApiError(403)), kSessionExpired);
    expect(userError(DiskApiError(429)), kRateLimited);
    expect(userError(DiskApiError(500)), kGenericError);
  });

  test('HTTP statuses: 401 auth, 429 rate-limit, others generic', () {
    expect(userError(dioError(DioExceptionType.badResponse, status: 401)),
        kAuthError);
    expect(userError(dioError(DioExceptionType.badResponse, status: 429)),
        kRateLimited);
    expect(userError(dioError(DioExceptionType.badResponse, status: 500)),
        kGenericError);
    expect(userError(core.HttpError(401, null)), kAuthError);
    expect(userError(core.HttpError(429, null)), kRateLimited);
    expect(userError(core.HttpError(503, 'oops')), kGenericError);
  });

  test('orchestrator stringified errors are mapped too', () {
    expect(userError('unauthorized'), kSessionExpired);
    expect(userError('429'), kRateLimited);
    expect(userError('DioException [bad response]...'), kGenericError);
  });

  test('unknown exceptions collapse to the generic text', () {
    expect(userError(StateError('boom')), kGenericError);
    expect(userError(Exception('x')), kGenericError);
  });

  test('no raw dollar-e leak: results never contain exception class names',
      () {
    for (final e in <Object>[
      dioError(DioExceptionType.badResponse, status: 500),
      core.HttpError(500, 'stacktrace-ish'),
      StateError('DioException'),
    ]) {
      final m = userError(e);
      expect(m.contains('Exception'), isFalse, reason: m);
      expect(m.contains('Error('), isFalse, reason: m);
    }
  });
}
