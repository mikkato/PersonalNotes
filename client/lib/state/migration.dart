/// v1.2 ФИЧА 5: «Переезд на другой сервер» — переиспользуемая, тестируемая
/// логика (UI-диалог в SettingsScreen тонкий; login инъективный для тестов).
library;

import '../crypto/session.dart';
import '../db/dao.dart';
import '../util/applog.dart';
import 'api_provider.dart';

/// 1) login на новом сервере с теми же email+паролем (MK = f(email,password)
/// не меняется — email остаётся, тот же пароль, тот же ключ);
/// 2) сервер принял → server_url, access-токен, refresh из ответа;
/// 3) sync-курсор в 0 + ВСЕ items dirty=true (ghosts остаются — база merge);
/// 4) вызывающий запускает syncNow() — заметки выгружаются на новый сервер.
/// Ошибка login (401 и т.п.) бросается наружу ДО любой записи — старый
/// сервер остаётся настроен.
Future<void> migrateServer({
  required String newUrl,
  required String email,
  required String password,
  required String deviceName,
  required Dao dao,
  required MkSession session,
  required void Function(String access) onAccess,
  Future<({String access, String? refresh})> Function(
          String url, String email, String password, String deviceName)
      login = loginProbe,
}) async {
  final res = await login(newUrl, email, password, deviceName);
  await dao.metaSet('server_url', newUrl);
  onAccess(res.access);
  await session.saveAccessToken(res.access);
  if (res.refresh != null) await session.saveRefreshToken(res.refresh!);
  await dao.markAllDirtyAndResetCursor();
  AppLog.i('migration',
      'сервер переключён на $newUrl; курсор 0, все заметки помечены на выгрузку');
}
