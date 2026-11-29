/// Recovery Kit client wrapper (RECOVERY_KIT_DESIGN D1–D6): thin app-level
/// facade over `pncore`'s kit port — generation, `.pnkit` file export via
/// path_provider + share_plus, restore from file + words/codes.
///
/// Crypto lives exclusively in pncore (pn-core/dart/lib/src/kit.dart); this
/// file only orchestrates: run heavy KDF work off the UI thread (compute,
/// same pattern as CryptoIsolate), write the sealed file to a temp dir, and
/// surface the design's single opaque error text on any failure.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:share_plus/share_plus.dart';

/// Design D6: one error formulation for every restore failure — never
/// distinguish "wrong file" from "broken codes" (no oracle).
const String kitRestoreError = 'не удалось восстановить: проверьте файл и коды';

/// Everything the client holds right after kit generation. Never persisted
/// except the sealed [fileBytes]; codes/words/kitKey live in memory only
/// (D6: «показать коды» физически невозможно после ухода с экрана).
class ClientKit {
  final String email;
  final Uint8List kitKey;
  final List<String> words;
  final List<String> codes; // formatted 14-14-14-14, exactly 12
  final Uint8List keycheck; // 16B = kitFp sent to the server
  final Uint8List fileBytes; // sealed .pnkit payload
  const ClientKit(this.email, this.kitKey, this.words, this.codes,
      this.keycheck, this.fileBytes);

  String get kitFpHex => hex(keycheck);
}

String hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List unhex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(2 * i, 2 * i + 2), radix: 16);
  }
  return out;
}

// ---- isolate jobs (Argon2id ~1.3s+ must not block the UI, §7) ----

core.KitResult _generateJob((String, Uint8List) a) =>
    core.generateKit(a.$1, a.$2);

({Uint8List mk, Map<String, dynamic> payload}) _restoreJob(
    (Uint8List, String, List<String>?, List<String>?) a) {
  final (mk, payload) = core.restoreKit(a.$1, a.$2,
      words: a.$3, codes: a.$4);
  return (mk: mk, payload: payload);
}

/// Generate a fresh kit for [email] sealing the current [mk] (D3: client-side
/// only, server sees nothing but the fingerprint). ~1.5s Argon2 runs in an
/// isolate via compute (CryptoIsolate pattern).
Future<ClientKit> generateClientKit(String email, Uint8List mk) async {
  final r = await compute(_generateJob, (email, mk));
  return ClientKit(r.email, r.kitKey, r.words, r.codes, r.keycheck, r.file);
}

/// Open `.pnkit` bytes with words OR >=4 codes -> MK. Throws StateError with
/// the single design error text on ANY failure (D6/E1: no failure detail).
Future<Uint8List> restoreMkFromFile(
    Uint8List fileBytes, String email,
    {List<String>? words, List<String>? codes}) async {
  try {
    final r = await compute(_restoreJob, (fileBytes, email, words, codes));
    return r.mk;
  } catch (_) {
    throw StateError(kitRestoreError);
  }
}

/// Server `verifier` for a NEW password (D4 recovery-reset body):
/// hex Argon2id(pw, SHA256("pn/v1|"+email)) — same recipe as pncore register.
Uint8List _verifierJob((String, String) a) => core.argon2idRaw(
    Uint8List.fromList(utf8.encode(a.$2)), core.kdfSalt(a.$1));

Future<String> verifierHex(String email, String password) async =>
    hex(await compute(_verifierJob, (email, password)));

/// keycheck (16B kit_fp) recomputed from a restored MK (Part D) — the
/// recovery-reset proof of MK possession.
Uint8List kitKeycheckOf(Uint8List mk, String email) =>
    core.kitKeycheck(mk, email);

/// File name per D6: `pn-recovery-<ULID8>.pnkit`.
String kitFileName() =>
    'pn-recovery-${core.ulid().substring(0, 8)}.pnkit';

/// Write the sealed file into the app temp dir (never a public shared dir by
/// default — D6) and hand it to the platform share sheet via share_plus.
/// Returns the written file so callers/tests can assert the exact bytes.
Future<File> exportKitFile(Uint8List fileBytes,
    {String? fileName, bool share = true, Directory? directory}) async {
  final dir = directory ?? await getTemporaryDirectory();
  final f = File(p.join(dir.path, fileName ?? kitFileName()));
  await f.writeAsBytes(fileBytes, flush: true);
  if (share) {
    // share_plus 10.x API. toWidget/toPosition are only required on iPad
    // (popover anchor); a default constructor keeps the phone path simple.
    await Share.shareXFiles(
      [XFile(f.path, mimeType: 'application/octet-stream')],
      subject: 'PersonalNotes recovery kit',
    );
  }
  return f;
}
