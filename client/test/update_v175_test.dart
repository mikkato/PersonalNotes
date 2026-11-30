import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/update/update_service.dart';

class _JsonAdapter implements HttpClientAdapter {
  _JsonAdapter(this.payload);
  final Object? payload;
  @override
  void close({bool force = false}) {}
  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? b,
      Future<void>? c) async {
    await Future.delayed(Duration.zero);
    return ResponseBody.fromString(jsonEncode(payload), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }
}

Map<String, dynamic> gh(String tag, {int size = 100}) => {
      'tag_name': tag,
      'assets': [
        {'name': 'notes.txt', 'browser_download_url': 'x', 'size': 1},
        {
          'name': 'app-release-1.7.5.apk',
          'browser_download_url': 'https://dl/app.apk',
          'size': size
        },
      ]
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // package_info_plus в тестах: канал заглушен, сборка 0 -> любой v1.x новее
    const ch = MethodChannel('dev.fluttercommunity.plus/package_info');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async {
      if (call.method == 'getAll') {
        return <String, String>{
          'appName': 'PNote',
          'packageName': 'ru.mytolm.personalnotes',
          'version': '1.7.4',
          'buildNumber': '14'
        };
      }
      return null;
    });
  });

  test('tagToCode: v1.7.5 -> 10705, мусор -> null', () {
    expect(UpdateService.tagToCode('v1.7.5'), 10705);
    expect(UpdateService.tagToCode('v1.10.12'), 11012);
    expect(UpdateService.tagToCode('release-9'), isNull);
  });

  test('check: релиз новее текущей сборки (14 < 10705) -> UpdateInfo', () async {
    // package_info_plus в тесте вернёт 0.0.0+0 -> любой v1.x новее
    final svc = UpdateService(
        dio: Dio()..httpClientAdapter = _JsonAdapter(gh('v1.7.5', size: 42)));
    final info = await svc.check();
    expect(info, isNotNull);
    expect(info!.version, 'v1.7.5');
    expect(info.apkUrl, 'https://dl/app.apk');
    expect(info.sizeBytes, 42);
  });

  test('check: релиз без apk-ассета -> null', () async {
    final svc = UpdateService(
        dio: Dio()
          ..httpClientAdapter = _JsonAdapter(
              {'tag_name': 'v9.9.9', 'assets': []}));
    expect(await svc.check(), isNull);
  });

  test('check: строковый ответ декодируется', () async {
    final svc = UpdateService(
        dio: Dio()
          ..httpClientAdapter = _JsonAdapter(gh('v1.7.6')));
    final info = await svc.check();
    expect(info!.version, 'v1.7.6');
  });
}
