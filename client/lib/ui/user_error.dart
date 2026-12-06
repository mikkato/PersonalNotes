/// MAJOR (UX): raw exception strings ('$e') must never reach the user. This
/// mapper collapses transport/HTTP failures into short RU formulations; the
/// raw error goes to debugPrint at the call site for diagnostics.
///
/// D6 invariant preserved: recovery crypto failures keep their own single
/// no-oracle text inside the recover flow — this mapper is for transport/API
/// errors only.
library;

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:pncore/pncore.dart' as core;

import '../crypto/biometric_unlock.dart';
import '../sync/yadisk_transport.dart';

const String kNetworkError = 'Диск недоступен, проверьте сеть';
const String kAuthError = 'Неверное имя хранилища или мастер-пароль';
const String kRateLimited = 'Слишком много попыток, подождите';
const String kSessionExpired = 'Токен Яндекс.Диска недействителен — обновите его в настройках';
const String kDiskNotConfigured = 'Диск не настроен — задайте OAuth-токен в Настройки → Яндекс.Диск';
const String kForeignContainer = 'Контейнер на Диске зашифрован другим ключом или повреждён — локальные заметки в безопасности';
const String kLostUpdate =
    'Контейнер на Диске изменился параллельно — синхронизация повторится';
const String kGenericError = 'Не получилось, попробуйте ещё раз';
const String kBiometricFailed = 'Не вышло, используйте пароль';

String userError(Object e) {
  if (e is BiometricAuthFailed) return kBiometricFailed;
  // disk transport errors first — they are the app's real failure modes
  if (e is DiskAuthError) return kSessionExpired;
  if (e is DiskApiError) {
    if (e.statusCode == 429) return kRateLimited;
    if (e.statusCode == 401 || e.statusCode == 403) return kSessionExpired;
    return kGenericError;
  }
  if (e is core.TransportError) return kNetworkError;
  if (e is DioException) {
    switch (e.type) {
      case DioExceptionType.connectionError:
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return kNetworkError;
      case DioExceptionType.badResponse:
        return _byStatus(e.response?.statusCode);
      default:
        return kGenericError;
    }
  }
  if (e is SocketException) return kNetworkError;
  if (e is TimeoutException) return kNetworkError;
  // orchestrator stores stringified errors ('unauthorized', '500', '$e')
  if (e is String) {
    if (e == 'unauthorized') return kSessionExpired;
    if (e == 'offline') return kNetworkError;
    if (e == 'disk_not_configured') return kDiskNotConfigured;
    if (e == 'foreign_container') return kForeignContainer;
    if (e == 'lost_update') return kLostUpdate;
    final code = int.tryParse(e);
    if (code != null) return _byStatus(code);
  }
  return kGenericError;
}

String _byStatus(int? code) => switch (code) {
      401 => kAuthError,
      403 => kSessionExpired,
      429 => kRateLimited,
      _ => kGenericError,
    };
