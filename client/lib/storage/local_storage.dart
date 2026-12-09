import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../util/applog.dart';

/// v1.8.0 «Хранить локально»: папка для экспортных файлов.
///
/// Android: SAF (ACTION_OPEN_DOCUMENT_TREE) — приложение получает
/// persistable read/write грант на выбранную папку: право переживает
/// перезапуск, доступ к обычным приватным каталогам системы не требуется.
/// Гейт «локальный режим» (meta local_only) живёт отдельно — здесь только
/// хранилище файлов. Тесты подменяют [channel] или весь сервис.

/// Ошибка записи в SAF-папку с человекочитаемым текстом (показывается
/// пользователю как есть, без translator-заглушек).
class LocalWriteError implements Exception {
  final String message;
  LocalWriteError(this.message);
  @override
  String toString() => message;
}

class LocalStorage {
  static const channel = MethodChannel('pn/device');

  /// v1.9.5: системный выбор папки (SAF) открыт — Shell НЕ должен ронять MK
  /// на паузе. Возврат из пикера — это не «приложение сворачивали»: сброс MK
  /// выкидывал юзера на UnlockScreen (pushAndRemoveUntil убивал ExportScreen)
  /// и экспорт не записывался.
  static bool pickerActive = false;

  /// v1.9.7: обернуть ЛЮБУЮ чужую активность поверх приложения (SAF-пикер,
  /// share sheet) — на время вызова Shell не роняет MK на паузе. Тот же
  /// прецедент, что biometricUnlock.authInProgress: приложение видно
  /// пользователю, окно MK не длиннее самого диалога.
  static Future<R> duringForeignActivity<R>(Future<R> Function() body) async {
    pickerActive = true;
    try {
      return await body();
    } finally {
      pickerActive = false;
    }
  }

  /// Вызвать системный выбор папки. null = пользователь отменил.
  Future<String?> chooseFolder() async {
    pickerActive = true;
    try {
      final r = await channel.invokeMethod<String>('chooseFolder');
      AppLog.i('storage',
          r == null ? 'выбор папки отменён' : 'папка выбрана: $r');
      return r;
    } on PlatformException catch (e) {
      AppLog.e('storage', 'chooseFolder: ${e.message}');
      rethrow;
    } finally {
      pickerActive = false;
    }
  }

  /// {ok, granted, name} — имя папки и жив ли persistable-грант на запись.
  Future<Map> folderInfo(String uri) async {
    try {
      final r = await channel.invokeMapMethod<String, dynamic>(
          'folderInfo', {'uri': uri});
      return r ?? const {'ok': false};
    } on PlatformException catch (e) {
      AppLog.e('storage', 'folderInfo: ${e.message}');
      return {'ok': false, 'error': e.message};
    }
  }

  /// Записать файл в SAF-папку. [srcPath] — готовый файл на диске (так
  /// экспорт любого размера не упирается в лимит binder-транзакции).
  /// Возвращает путь для показа пользователю; ошибка — Exception с
  /// человекочитаемым текстом (ExportScreen показывает его как есть).
  Future<String> writeExport(String uri, String name,
      {String? srcPath, List<int>? bytes}) async {
    assert(srcPath != null || bytes != null);
    final r = await channel.invokeMapMethod<String, dynamic>(
        'writeToFolder', <String, dynamic>{
      'uri': uri,
      'name': name,
      if (srcPath != null) 'srcPath': srcPath else 'dataB64': base64Encode(bytes!),
    });
    if (r == null || r['ok'] != true) {
      throw LocalWriteError(r?['error']?.toString() ?? 'запись не выполнена');
    }
    final path = r['path'] as String? ?? name;
    AppLog.i('storage', 'экспорт записан в папку: $path');
    return path;
  }

  /// Снять грант (пользователь сменил/забыл папку).
  Future<void> forgetFolder(String uri) async {
    try {
      await channel.invokeMethod('forgetFolder', {'uri': uri});
      AppLog.i('storage', 'грант на папку снят');
    } on PlatformException catch (e) {
      AppLog.e('storage', 'forgetFolder: ${e.message}');
    }
  }
}

/// Сервис доступ везде (на десктопе/тестах канал молчит — PlatformException
/// вызывающий слой переводит в понятный текст).
final localStorageProvider = Provider<LocalStorage>((_) => LocalStorage());
