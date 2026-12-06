import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../util/applog.dart';

/// Минимальный Sink для chunked-конверсии sha256 (без зависимости convert).
class _DigestSink implements Sink<Digest> {
  Digest? _value;
  Digest? get value => _value;
  @override
  void add(Digest data) => _value = data;
  @override
  void close() {}
}

/// Обновление по воздуху (v1.7.5): GitHub Releases mikkato/PersonalNotes.
/// Проверка — публичный API latest; скачивание APK в кэш приложения;
/// установка — системный диалог Android (open_filex/FileProvider), затем
/// приложение перезапускается пользователем/системой после установки.
class UpdateInfo {
  final String version; // 'v1.7.5'
  final String apkUrl;
  final int sizeBytes;
  // RE2026 H8: sha256-дайджест APK из текста релиза ('sha256: <hex>');
  // null — в релизе его нет (старые релизы), проверка пропускается с логом.
  final String? sha256Hex;
  const UpdateInfo(this.version, this.apkUrl, this.sizeBytes,
      [this.sha256Hex]);
}

class UpdateService {
  static const repoApi =
      'https://api.github.com/repos/mikkato/PersonalNotes/releases/latest';

  final Dio _dio;
  UpdateService({Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
                connectTimeout: const Duration(seconds: 15),
                receiveTimeout: const Duration(seconds: 30),
                headers: {'Accept': 'application/vnd.github+json'}));

  /// 'v1.7.5' -> 10705 для сравнения; не парсится -> null.
  static int? tagToCode(String tag) {
    final m = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)').firstMatch(tag);
    if (m == null) return null;
    return int.parse(m.group(1)!) * 10000 +
        int.parse(m.group(2)!) * 100 +
        int.parse(m.group(3)!);
  }

  /// null = обновлений нет; бросает при сетевых ошибках (UI маппит).
  /// v1.8.1: сравниваем versionName (1.8.0 = 10800), а НЕ buildNumber —
  /// tagToCode никогда не сопоставим с versionCode (20/21), из-за чего
  /// «обновление» предлагалось бы вечно.
  Future<UpdateInfo?> check() async {
    final pi = await PackageInfo.fromPlatform();
    final cur = tagToCode(pi.version) ?? 0;
    final r = await _dio.get<dynamic>(repoApi);
    final data = r.data is String
        ? _jsonDecode(r.data as String)
        : r.data as Map<String, dynamic>;
    final tag = data['tag_name'] as String? ?? '';
    // RE2026 H8: sha256 APK публикуется в теле релиза ('sha256: <64 hex>').
    final bodyText = data['body'];
    final m = RegExp(r'sha256:\s*([0-9a-fA-F]{64})')
        .firstMatch(bodyText is String ? bodyText : '');
    final digest = m == null ? null : m.group(1)!.toLowerCase();
    final assets = (data['assets'] as List? ?? const []);
    for (final a in assets) {
      final name = a['name'] as String? ?? '';
      if (!name.endsWith('.apk')) continue;
      final url = a['browser_download_url'] as String? ?? '';
      final code = tagToCode(tag);
      final size = (a['size'] as num?)?.toInt() ?? 0;
      if (url.isEmpty || code == null) continue;
      AppLog.i('update', 'текущая версия ${pi.version} ($cur), релиз $tag ($code)');
      if (code > cur) return UpdateInfo(tag, url, size, digest);
      return null;
    }
    return null;
  }

  /// Инкрементальный sha256 по файлу (APK десятки МБ — без readAsBytes
  /// целиком). RE2026 H8.
  static Future<String> sha256OfFile(String path) async {
    final sink = _DigestSink();
    final input = sha256.startChunkedConversion(sink);
    await for (final chunk in File(path).openRead()) {
      input.add(chunk);
    }
    input.close();
    final d = sink.value;
    if (d == null) throw StateError('sha256 sink пуст');
    return d.toString();
  }

  static dynamic _jsonDecode(String s) => jsonDecode(s);

  /// Скачивает APK в кэш; прогресс 0..1 (или -1 неизвестен). Возвращает путь.
  Future<File> download(UpdateInfo info,
      {void Function(double)? onProgress}) async {
    final dir = await getExternalStorageDirectory();
    final f = File('${dir!.path}/update.apk');
    if (await f.exists()) await f.delete();
    await _dio.download(
      info.apkUrl,
      f.path,
      deleteOnError: true,
      onReceiveProgress: (got, total) {
        if (onProgress != null) {
          onProgress(total > 0 ? got / total : -1);
        }
      },
      options: Options(receiveTimeout: const Duration(minutes: 10)),
    );
    // RE2026 H8: целостность артефакта — без сверки sha256 любой подменённый
    // релиз (компрометация аккаунта/CI) ставился как «официальное обновление».
    if (info.sha256Hex == null) {
      AppLog.i('update', 'в релизе ${info.version} нет sha256 — проверка пропущена');
    } else {
      final got = await sha256OfFile(f.path);
      if (got != info.sha256Hex) {
        await f.delete();
        AppLog.e('update', StateError('sha256 mismatch: $got'));
        throw StateError('Контрольная сумма APK не совпала — установка отменена');
      }
      AppLog.i('update', 'sha256 APK совпал');
    }
    AppLog.i('update', 'APK скачан: ${await f.length()} байт');
    return f;
  }

  /// Системный диалог установки. Android сам предложит разрешение
  /// «установка из неизвестных источников», если оно не выдано.
  static Future<void> install(File apk) async {
    final r = await OpenFilex.open(apk.path);
    AppLog.i('update', 'запуск установки: ${r.type.name}');
    if (r.type != ResultType.done) {
      throw StateError('install refused: ${r.message}');
    }
  }

  static Future<String> currentVersion() async {
    final pi = await PackageInfo.fromPlatform();
    return '${pi.version}+${pi.buildNumber}';
  }
}
