import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pncore/pncore.dart' as core;

import '../crypto/session.dart';
import '../state/providers.dart';
import '../util/applog.dart';

/// v1.7.8: «Расшифровать» — смена мастер-ключа на месте.
///
/// Классический сценарий: вход выполнен с неверной учётной записью/паролем
/// (MK выводится из email+пароля), либо ключ сменился при восстановлении.
/// Заметки при этом лежат в БД, но не читаются текущим MK. Процедура:
///  1) из введённых email/пароля выводится кандидат MK (Argon2, ~10 с);
///  2) ПРОБОВАНИЕ: кандидат должен аутентифицированно открыть конверты
///     (XChaCha20-Poly1305 — неверный ключ математически не пройдёт) НЕ
///     ХУЖЕ, чем текущий MK (v1.7.9: защита от «понижения» ключа, когда
///     кандидат открывает одну древнюю заметку, а текущий — все);
///  3) только после пробования кандидат становится MK сессии.
/// Ни один шифртекст не перезапечатывается — данные на диске не меняются.
/// v1.7.9: пробег по конвертам — в изоляторе (правило «crypto always in
/// isolate»); при смене email токены старой учётки стираются, чтобы заметки
/// под новым MK не ушли в чужое облако.
typedef MkDerive = Future<List<int>> Function(String email, String password);

enum RekeyResult {
  /// кандидат открыл заметки — они снова читаемы
  ok,

  /// ключ не подошёл (ни один конверт не открылся), открыл хуже текущего
  /// или пустой ввод
  rejected,

  /// нет ни одной заметки, чтобы проверить ключ
  noNotes,
}

class RekeyService {
  /// tearoff `.read` (есть и у WidgetRef, и у ProviderRef) — сервис живёт
  /// в провайдере, а создаваться может из любого места.
  final T Function<T>(ProviderListenable<T> provider) read;
  final MkDerive derive;
  // v1.7.9: in-flight guard — два конкурентных rekey (Enter+клик) дают два
  // Argon2 и два setMk; второй — всегда лишний.
  bool _inFlight = false;
  RekeyService(this.read, {MkDerive? derive})
      : derive = derive ??
            ((email, pw) async =>
                (await CryptoIsolate.mkFromPassword(email, pw)).toList());

  /// Сколько конвертов ключ открыл аутентифицированно. [pairs] — (item id,
  /// envelope b64): AAD привязан к id, голые конверты передать нельзя.
  /// v1.7.9: боевой путь — compute (crypto always in isolate); в тестах
  /// подменяется инстанс-полем [opener] (isolate-порты не живут в FakeAsync).
  static Future<int> openCount(List<(String, String)> pairs, Uint8List mk) =>
      compute(_openCountJob, (pairs, mk));

  Future<int> Function(List<(String, String)>, Uint8List) opener = openCount;

  /// Проба кандидата идёт на всех заметках БД (в т.ч. в корзине — там тоже
  /// конверты).
  Future<List<(String, String)>> noteEnvelopes() async {
    final db = read(databaseProvider);
    final rows = await (db.select(db.items)
          ..where((t) => t.kind.equals('note')))
        .get();
    return rows.map((r) => (r.id, r.bodyEnvelopeB64)).toList();
  }

  Future<RekeyResult> rekey(
      {required String email, required String password}) async {
    email = email.trim().toLowerCase();
    if (email.isEmpty || password.isEmpty) return RekeyResult.rejected;
    if (_inFlight) return RekeyResult.rejected;
    _inFlight = true;
    try {
      return await _rekeyInner(email, password);
    } finally {
      _inFlight = false;
    }
  }

  Future<RekeyResult> _rekeyInner(
      String email, String password) async {
    final pairs = await noteEnvelopes();
    if (pairs.isEmpty) return RekeyResult.noNotes;
    final mkBytes = await derive(email, password);
    final mk = _asMk(mkBytes);
    final candOpened = await opener(pairs, mk);
    if (candOpened == 0) {
      AppLog.i('rekey', 'кандидат MK не открыл ни один конверт — отвергнут');
      return RekeyResult.rejected;
    }
    final session = read(mkSessionProvider);
    final cur = session.mk;
    if (cur != null) {
      final curOpened = await opener(pairs, cur);
      if (curOpened > candOpened) {
        AppLog.i('rekey',
            'кандидат открыл $candOpened строк, текущий ключ — $curOpened: понижение отвергнуто');
        return RekeyResult.rejected;
      }
    }
    // доказан. Если учётка меняется — токены старой учётки не должны
    // пережить замену (иначе заметки под новым MK улетят в чужое облако).
    final oldEmail = read(emailProvider);
    if (oldEmail != null && oldEmail != email) {
      AppLog.i('rekey', 'смена учётки — токены старой выбрасываются');
      await session.clearAll(); // MK/токены/биометрическая копия — всё;
      // ниже setMk запишет доказанный ключ заново
    }
    // v1.7.9 (I2): email-мета пишется ДО setMk. Разрыв между шагами даёт
    // «email новый, MK старый» — разблокировка выведет MK из нового email,
    // он доказан на конвертах и пройдёт; обратный порядок блокировал
    // пользователя на его же аккаунте.
    await read(daoProvider).metaSet('email', email);
    await session.setMk(mk);
    if (await read(daoProvider).metaGet('biometric_unlock') == '1') {
      await session.storeBiometricMk(mk);
    }
    read(emailProvider.notifier).state = email;
    AppLog.i('rekey',
        'MK заменён проверенным ключом — открыто $candOpened из ${pairs.length}');
    await read(notesProvider.notifier).refresh();
    return RekeyResult.ok;
  }
}

int _openCountJob((List<(String, String)>, Uint8List) a) {
  var n = 0;
  for (final (id, env) in a.$1) {
    try {
      core.unsealNote(id, a.$2, env);
      n++;
    } catch (_) {
      continue;
    }
  }
  return n;
}

final rekeyServiceProvider =
    Provider<RekeyService>((ref) => RekeyService(ref.read));

Uint8List _asMk(List<int> l) =>
    l is Uint8List ? l : Uint8List.fromList(l);
