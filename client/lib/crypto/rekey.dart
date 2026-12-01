import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pncore/pncore.dart' as core;

import '../crypto/session.dart';
import '../db/dao.dart';
import '../state/providers.dart';
import '../util/applog.dart';

/// v1.7.8: «Расшифровать» — смена мастер-ключа на месте.
///
/// Классический сценарий: вход выполнен с неверной учётной записью/паролем
/// (MK выводится из email+пароля), либо ключ сменился при восстановлении.
/// Заметки при этом лежат в БД, но не читаются текущим MK. Процедура:
///  1) из введённых email/пароля выводится кандидат MK (Argon2, ~10 с);
///  2) ПРОБОВАНИЕ: кандидат должен открыть хотя бы один существующий
///     конверт (XChaCha20-Poly1305 аутентифицирован — неверный ключ
///     математически не пройдёт). Ни один конверт не открылся — ключ
///     отвергается, БД не тронута;
///  3) только после успешного пробования кандидат становится MK сессии и
///     кладётся в secure storage; заметки расшифровываются на месте,
///     перезапечат данных НЕ выполняется (данные не меняются).
/// Данные на диске не пишутся вообще, пока кандидат не доказан.
typedef MkDerive = Future<List<int>> Function(String email, String password);

enum RekeyResult {
  /// кандидат открыл заметки — они снова читаемы
  ok,

  /// ключ не подошёл (ни один конверт не открылся) или пустой ввод
  rejected,

  /// нет ни одной заметки, чтобы проверить ключ
  noNotes,
}

class RekeyService {
  /// tearoff `.read` (есть и у WidgetRef, и у ProviderRef) — сервис живёт
  /// в провайдере, а создаваться может из любого места.
  final T Function<T>(ProviderListenable<T> provider) read;
  final MkDerive derive;
  RekeyService(this.read, {MkDerive? derive})
      : derive = derive ??
            ((email, pw) async =>
                (await CryptoIsolate.mkFromPassword(email, pw)).toList());

  /// Кандидат открыл хотя бы один конверт из rows? Проверка аутентифицированная.
  static bool candidateOpensRows(List<NoteRow> rows, Uint8List mk) {
    for (final r in rows) {
      try {
        core.unsealNote(r.id, mk, r.envelopeB64);
        return true;
      } catch (_) {
        continue;
      }
    }
    return false;
  }

  Future<RekeyResult> rekey(
      {required String email, required String password}) async {
    email = email.trim().toLowerCase();
    if (email.isEmpty || password.isEmpty) return RekeyResult.rejected;
    // кандидата проверяем на ВСЕХ строках заметок (в т.ч. удалённых —
    // в корзине тоже лежат конверты)
    final db = read(databaseProvider);
    final rows = await (db.select(db.items)
          ..where((t) => t.kind.equals('note')))
        .get();
    if (rows.isEmpty) return RekeyResult.noNotes;
    final mkBytes = await derive(email, password);
    final mk = _asMk(mkBytes);
    final opened = candidateOpensRows(
        rows
            .map((r) => NoteRow(
                id: r.id,
                kind: r.kind,
                envelopeB64: r.bodyEnvelopeB64,
                openMeta: const {},
                version: r.version,
                syncedVersion: r.syncedVersion,
                updatedAt: r.updatedAt,
                dirty: r.dirty,
                title: '',
                text: '',
                meta: const {}))
            .toList(),
        mk);
    if (!opened) {
      AppLog.i('rekey', 'кандидат MK не открыл ни один конверт — отвергнут');
      return RekeyResult.rejected;
    }
    // доказан: становимся им. setMk пишет в secure storage (best-effort),
    // биометрическую копию перезаряжаем, если опция включена.
    final session = read(mkSessionProvider);
    await session.setMk(mk);
    if (await read(daoProvider).metaGet('biometric_unlock') == '1') {
      await session.storeBiometricMk(mk);
    }
    await read(daoProvider).metaSet('email', email);
    read(emailProvider.notifier).state = email;
    AppLog.i('rekey',
        'MK заменён проверенным ключом — строк-кандидатов: ${rows.length}');
    await read(notesProvider.notifier).refresh();
    return RekeyResult.ok;
  }
}

final rekeyServiceProvider =
    Provider<RekeyService>((ref) => RekeyService(ref.read));

Uint8List _asMk(List<int> l) =>
    l is Uint8List ? l : Uint8List.fromList(l);
