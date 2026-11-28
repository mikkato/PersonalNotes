import 'package:dio/dio.dart';

/// App-level HTTP (design checklist 17). pncore sync uses its own Transport;
/// Dio here covers auth + revisions/revert with the refresh interceptor.
class ApiClient {
  final Dio dio;
  final Future<String?> Function() accessToken;
  final Future<String?> Function() refreshToken;
  final Future<void> Function(String newAccess, String? newRefresh)?
      onRotated;
  final Future<void> Function()? onAuthLost;

  ApiClient({
    required String baseUrl,
    required this.accessToken,
    required this.refreshToken,
    this.onRotated,
    this.onAuthLost,
  }) : dio = Dio(BaseOptions(baseUrl: baseUrl, connectTimeout: const Duration(seconds: 15))) {
    dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) async {
        final t = await accessToken();
        if (t != null) options.headers['Authorization'] = 'Bearer $t';
        handler.next(options);
      },
      onError: (e, handler) async {
        if (e.response?.statusCode == 401 && e.requestOptions.extra['retried'] != true) {
          try {
            final r = await refreshToken();
            if (r == null) {
              await onAuthLost?.call();
              return handler.next(e);
            }
            final resp = await Dio(BaseOptions(baseUrl: e.requestOptions.baseUrl))
                .post('/api/auth/refresh', data: {'refresh': r});
            final access = resp.data['access'] as String;
            final newRefresh = resp.data['refresh'] as String?;
            await onRotated?.call(access, newRefresh);
            e.requestOptions.extra['retried'] = true;
            e.requestOptions.headers['Authorization'] = 'Bearer $access';
            final retry = await dio.fetch(e.requestOptions);
            return handler.resolve(retry);
          } catch (_) {
            await onAuthLost?.call();
          }
        }
        handler.next(e);
      },
    ));
  }

  Future<Map<String, dynamic>> login(
      String email, String password, String deviceName) async {
    final r = await dio.post('/api/auth/login', data: {
      'email': email,
      'password': password,
      'device_name': deviceName,
    });
    return Map<String, dynamic>.from(r.data as Map);
  }

  Future<List<Map<String, dynamic>>> revisions(String id,
      {int limit = 50, int offset = 0}) async {
    final r = await dio.get('/api/items/$id/revisions',
        queryParameters: {'limit': limit, 'offset': offset});
    return ((r.data as Map)['revisions'] as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  Future<Map<String, dynamic>> revert(String id, int toVersion, int ifMatch) async {
    final r = await dio.post('/api/items/$id/revert',
        data: {'toVersion': toVersion},
        options: Options(headers: {'If-Match': '$ifMatch'}));
    return Map<String, dynamic>.from(r.data as Map);
  }
}
