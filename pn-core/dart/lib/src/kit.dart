/// Recovery Kit per docs/RECOVERY_KIT_DESIGN.md — Dart port of pncore/kit.py.
///
/// * FK = HKDF-SHA256(Argon2id(KitKey raw bytes, SHA256("pn/v1|kit|"+email_lc),
///   65536/3/1/32B), salt="pn/kit", 32B) — D1.
/// * `.pnkit` = "PNRK1" | ver | salt(32) | m(4 BE) | t | p | nonce(24) | sealed
///   (XChaCha20-Poly1305, AAD = "PNRK1" || email_lc) — Part B.
/// * 12 Shamir codes over GF(2^8) 0x11B, k=4/n=12; payload ver|index|share32|
///   fletcher8 (35B) -> Crockford base32 no I/L/O/U, exactly 56 chars (Part C).
/// * keycheck = HMAC-SHA256(MK, "pn/v1|kit|kcheck|"+email_lc)[:16] (Part D).
///
/// All failures collapse into one opaque [KitException] (no error oracle).
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;

import 'crypto.dart' show argon2idRaw, canonicalJsonEncode;
import 'gf256.dart';
import 'hkdf.dart';
import 'xchacha.dart';

const List<int> kitMagic = [0x50, 0x4E, 0x52, 0x4B, 0x31]; // "PNRK1"
const int kitVersion = 0x01;
const String kitPrefix = 'pn/v1|kit|';
final Uint8List hkdfKitSalt =
    Uint8List.fromList(utf8.encode('pn/kit'));
const int kitKeyLen = 32;
const int kitNonceLen = 24;
const int kitTagLen = 16;
const int kitArgonM = 65536;
const int kitArgonT = 3;
const int kitArgonP = 1;
const int kitHeaderLen = 68;
const int shamirK = 4;
const int shamirN = 12;
const int codeLen = 56;

/// Crockford base32 without I L O U (design C3).
const String kitAlphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

class KitException implements Exception {
  final String message;
  KitException(this.message);
  @override
  String toString() => 'KitException: $message';
}

// ---- wordlist256 (D2): first 256 BIP-39 EN words, byte <-> word ----

const List<String> wordlist256 = [
  'abandon', 'ability', 'able', 'about', 'above', 'absent', 'absorb', 'abstract',
  'absurd', 'abuse', 'access', 'accident', 'account', 'accuse', 'achieve', 'acid',
  'acoustic', 'acquire', 'across', 'act', 'action', 'actor', 'actress', 'actual',
  'adapt', 'add', 'addict', 'address', 'adjust', 'admit', 'adult', 'advance',
  'advice', 'aerobic', 'affair', 'afford', 'afraid', 'again', 'age', 'agent',
  'agree', 'ahead', 'aim', 'air', 'airport', 'aisle', 'alarm', 'album',
  'alcohol', 'alert', 'alien', 'all', 'alley', 'allow', 'almost', 'alone',
  'alpha', 'already', 'also', 'alter', 'always', 'amateur', 'amazing', 'among',
  'amount', 'amused', 'analyst', 'anchor', 'ancient', 'anger', 'angle', 'angry',
  'animal', 'ankle', 'announce', 'annual', 'another', 'answer', 'antenna', 'antique',
  'anxiety', 'any', 'apart', 'apology', 'appear', 'apple', 'approve', 'april',
  'arch', 'arctic', 'area', 'arena', 'argue', 'arm', 'armed', 'armor',
  'army', 'around', 'arrange', 'arrest', 'arrive', 'arrow', 'art', 'artefact',
  'artist', 'artwork', 'ask', 'aspect', 'assault', 'asset', 'assist', 'assume',
  'asthma', 'athlete', 'atom', 'attack', 'attend', 'attitude', 'attract', 'auction',
  'audit', 'august', 'aunt', 'author', 'auto', 'autumn', 'average', 'avocado',
  'avoid', 'awake', 'aware', 'away', 'awesome', 'awful', 'awkward', 'axis',
  'baby', 'bachelor', 'bacon', 'badge', 'bag', 'balance', 'balcony', 'ball',
  'bamboo', 'banana', 'banner', 'bar', 'barely', 'bargain', 'barrel', 'base',
  'basic', 'basket', 'battle', 'beach', 'bean', 'beauty', 'because', 'become',
  'beef', 'before', 'begin', 'behave', 'behind', 'believe', 'below', 'belt',
  'bench', 'benefit', 'best', 'betray', 'better', 'between', 'beyond', 'bicycle',
  'bid', 'bike', 'bind', 'biology', 'bird', 'birth', 'bitter', 'black',
  'blade', 'blame', 'blanket', 'blast', 'bleak', 'bless', 'blind', 'blood',
  'blossom', 'blouse', 'blue', 'blur', 'blush', 'board', 'boat', 'body',
  'boil', 'bomb', 'bone', 'bonus', 'book', 'boost', 'border', 'boring',
  'borrow', 'boss', 'bottom', 'bounce', 'box', 'boy', 'bracket', 'brain',
  'brand', 'brass', 'brave', 'bread', 'breeze', 'brick', 'bridge', 'brief',
  'bright', 'bring', 'brisk', 'broccoli', 'broken', 'bronze', 'broom', 'brother',
  'brown', 'brush', 'bubble', 'buddy', 'budget', 'buffalo', 'build', 'bulb',
  'bulk', 'bullet', 'bundle', 'bunker', 'burden', 'burger', 'burst', 'bus',
  'business', 'busy', 'butter', 'buyer', 'buzz', 'cabbage', 'cabin', 'cable',
];

final Map<String, int> _wordIndex = {
  for (var i = 0; i < wordlist256.length; i++) wordlist256[i]: i
};

List<String> keyToWords(Uint8List key) {
  if (key.length != kitKeyLen) throw KitException('kit key must be 32 bytes');
  return [for (final b in key) wordlist256[b]];
}

Uint8List wordsToKey(List<String> words) {
  final toks = <String>[];
  for (final w in words) {
    toks.addAll(w.split(RegExp(r'\s+')).where((t) => t.isNotEmpty));
  }
  if (toks.length != 32) throw KitException('expected 32 words, got ${toks.length}');
  final out = Uint8List(32);
  for (var i = 0; i < 32; i++) {
    final idx = _wordIndex[toks[i].toLowerCase()];
    if (idx == null) throw KitException('unknown word: ${toks[i]}');
    out[i] = idx;
  }
  return out;
}

// ---- KDF (D1) ----

Uint8List kitArgonSalt(String email) =>
    Uint8List.fromList(c.sha256
        .convert(utf8.encode('$kitPrefix${email.toLowerCase()}')).bytes);

Uint8List kitFk(Uint8List kitKey, String email, [Uint8List? salt]) {
  if (kitKey.length != kitKeyLen) throw KitException('kit key must be 32 bytes');
  final s = salt ?? kitArgonSalt(email);
  final ikm = argon2idRaw(kitKey, s);
  return hkdfSha256(ikm: ikm, salt: hkdfKitSalt,
      info: Uint8List(0), length: 32);
}

Uint8List _kitAad(String email) =>
    Uint8List.fromList([...kitMagic, ...utf8.encode(email.toLowerCase())]);

/// Payload JSON inside the file: canonical sorted compact JSON (D1).
Uint8List kitPayloadJson(String email, Uint8List mk, {String? createdAt}) {
  if (mk.length != kitKeyLen) throw KitException('master key must be 32 bytes');
  final payload = {
    'v': 1,
    'email': email.toLowerCase(),
    'masterKeyHex': _hex(mk),
    'createdAt': createdAt ??
        DateTime.now().toUtc().toIso8601String().substring(0, 23) + 'Z',
  };
  return Uint8List.fromList(utf8.encode(canonicalJsonEncode(payload)));
}

// ---- .pnkit file (Part B) ----

Uint8List sealKitFile(String email, Uint8List kitKey, Uint8List mk,
    {Uint8List? nonce, String? createdAt}) {
  final emailLc = email.toLowerCase();
  if (kitKey.length != kitKeyLen) throw KitException('kit key must be 32 bytes');
  final salt = kitArgonSalt(emailLc);
  final n = nonce ?? _rand(kitNonceLen);
  if (n.length != kitNonceLen) throw KitException('bad nonce length');
  final fk = kitFk(kitKey, emailLc, salt);
  final sealed = XChaCha20Poly1305.seal(
      fk, n, kitPayloadJson(emailLc, mk, createdAt: createdAt), _kitAad(emailLc));
  final header = Uint8List(kitHeaderLen)
    ..setRange(0, 5, Uint8List.fromList(kitMagic))
    ..[5] = kitVersion
    ..setRange(6, 38, salt);
  header.buffer.asByteData().setUint32(38, kitArgonM, Endian.big);
  header[42] = kitArgonT;
  header[43] = kitArgonP;
  header.setRange(44, 68, n);
  return Uint8List.fromList([...header, ...sealed]);
}

/// Open `.pnkit` with KitKey -> (MK bytes, payload map). Any failure: KitException.
(Uint8List, Map<String, dynamic>) openKitFile(
    Uint8List fileBytes, String email, Uint8List kitKey) {
  final emailLc = email.toLowerCase();
  final b = fileBytes;
  if (b.length < kitHeaderLen + kitNonceLen + kitTagLen) {
    throw KitException('truncated kit file');
  }
  for (var i = 0; i < 5; i++) {
    if (b[i] != kitMagic[i]) throw KitException('bad magic/version');
  }
  if (b[5] != kitVersion) throw KitException('bad magic/version');
  final salt = Uint8List.sublistView(b, 6, 38);
  final m = b.buffer.asByteData().getUint32(b.offsetInBytes + 38, Endian.big);
  final t = b[42];
  final p = b[43];
  if (m != kitArgonM || t != kitArgonT || p != kitArgonP) {
    throw KitException('bad kdf params');
  }
  final nonce = Uint8List.sublistView(b, 44, 68);
  final sealed = Uint8List.sublistView(b, 68);
  if (_hex(salt) != _hex(kitArgonSalt(emailLc))) throw KitException('bad salt');
  final fk = kitFk(kitKey, emailLc, salt);
  Uint8List plain;
  try {
    plain = XChaCha20Poly1305.open(fk, nonce, sealed, _kitAad(emailLc));
  } catch (e) {
    throw KitException('kit file did not open');
  }
  Object? payload;
  try {
    payload = jsonDecode(utf8.decode(plain));
  } catch (e) {
    throw KitException('kit file did not open');
  }
  if (payload is! Map || payload['v'] != 1) throw KitException('bad payload');
  final mkHex = payload['masterKeyHex'];
  if (mkHex is! String || mkHex.length != 64) throw KitException('bad payload');
  final mk = _unhex(mkHex);
  if (payload['email'] != emailLc) throw KitException('bad payload');
  return (mk, Map<String, dynamic>.from(payload));
}

// ---- Shamir (C1/C2) ----

class Share {
  final int x;
  final Uint8List share;
  Share(this.x, this.share);
}

/// Split 32-byte secret into n=12 shares at x=1..12 (random degree-3 polys).
List<Share> shamirSplit(Uint8List secret) {
  if (secret.length != kitKeyLen) throw KitException('secret must be 32 bytes');
  final rng = Random.secure();
  final shares = [for (var i = 0; i < shamirN; i++) Uint8List(kitKeyLen)];
  for (var j = 0; j < kitKeyLen; j++) {
    final coeffs = <int>[
      secret[j],
      for (var i = 0; i < shamirK - 1; i++) rng.nextInt(256),
    ];
    for (var i = 0; i < shamirN; i++) {
      shares[i][j] = gfEval(coeffs, i + 1);
    }
  }
  return [for (var i = 0; i < shamirN; i++) Share(i + 1, shares[i])];
}

/// Lagrange at x=0 per coordinate; KitException on dup x or <4 points.
Uint8List shamirRecover(List<Share> pts) {
  if (pts.length < shamirK) throw KitException('need at least 4 codes');
  final xs = pts.map((p) => p.x).toList();
  if (xs.toSet().length != xs.length) throw KitException('duplicate code index');
  for (final p in pts) {
    if (p.x < 1 || p.x > 255 || p.share.length != kitKeyLen) {
      throw KitException('bad code');
    }
  }
  final out = Uint8List(kitKeyLen);
  for (var j = 0; j < kitKeyLen; j++) {
    out[j] = lagrangeAtZero(xs, [for (final p in pts) p.share[j]]);
  }
  return out;
}

// ---- code encoding (C3) ----

int fletcher8(List<int> data) {
  var s1 = 0, s2 = 0;
  for (final b in data) {
    s1 = (s1 + b) & 0xFF;
    s2 = (s2 + s1) & 0xFF;
  }
  return s2;
}

String _b32Encode(Uint8List data) {
  // 35 bytes -> exactly 56 chars (280 bits); big-endian 5-bit groups.
  final n = data.length;
  final nchars = (n * 8 + 4) ~/ 5;
  final out = List<String>.filled(nchars, '');
  for (var i = 0; i < nchars; i++) {
    // bit offset of the i-th 5-bit group in the big-endian bit string
    final bit = i * 5;
    var v = 0;
    for (var k = 0; k < 5; k++) {
      final pos = bit + k;
      final byte = pos >> 3;
      final bitInByte = 7 - (pos & 7);
      final b = byte < n ? data[byte] : 0;
      v = (v << 1) | ((b >> bitInByte) & 1);
    }
    out[i] = kitAlphabet[v];
  }
  return out.join();
}

Uint8List _b32Decode(String s) {
  final total = s.length * 5;
  if (total % 8 != 0) throw KitException('bad code');
  final bytes = Uint8List(total ~/ 8);
  for (var i = 0; i < s.length; i++) {
    final v = kitAlphabet.indexOf(s[i]);
    if (v < 0) throw KitException('bad code');
    final bit = i * 5;
    for (var k = 0; k < 5; k++) {
      final pos = bit + k;
      bytes[pos >> 3] |= ((v >> (4 - k)) & 1) << (7 - (pos & 7));
    }
  }
  return bytes;
}

String encodeCode(int index, Uint8List share) {
  if (index < 1 || index > shamirN || share.length != kitKeyLen) {
    throw KitException('bad code input');
  }
  final body = Uint8List.fromList([kitVersion, index, ...share]);
  final payload = Uint8List.fromList([...body, fletcher8(body)]);
  return _b32Encode(payload);
}

/// Display form 14-14-14-14.
String formatCode(String code) =>
    [0, 14, 28, 42].map((i) => code.substring(i, i + 14)).join('-');

/// Upper-case, fold I/L->1, O->0, drop everything outside the alphabet.
String normalizeCode(String raw) {
  final sb = StringBuffer();
  for (final ru in raw.runes) {
    final ch = String.fromCharCode(ru);
    final folded = switch (ch) {
      'I' || 'i' || 'L' || 'l' => '1',
      'O' || 'o' => '0',
      _ => ch.toUpperCase(),
    };
    if (kitAlphabet.contains(folded) && folded.length == 1) sb.write(folded);
  }
  return sb.toString();
}

/// Code (any case/dashes) -> (index, share). KitException on any violation.
(int, Uint8List) decodeCode(String raw) {
  final s = normalizeCode(raw);
  if (s.length != codeLen) throw KitException('bad code');
  final payload = _b32Decode(s);
  if (payload[0] != kitVersion || payload[1] < 1 || payload[1] > shamirN) {
    throw KitException('bad code');
  }
  if (fletcher8(Uint8List.sublistView(payload, 0, 34)) != payload[34]) {
    throw KitException('bad code');
  }
  return (payload[1], Uint8List.sublistView(payload, 2, 34));
}

List<String> generateCodes(Uint8List kitKey) =>
    [for (final s in shamirSplit(kitKey)) encodeCode(s.x, s.share)];

/// >=4 raw codes -> KitKey (duplicate index rejected, C2).
Uint8List kitKeyFromCodes(List<String> codes) {
  final seen = <int, Share>{};
  for (final raw in codes) {
    final (x, share) = decodeCode(raw);
    if (seen.containsKey(x)) throw KitException('bad code');
    seen[x] = Share(x, share);
  }
  return shamirRecover(seen.values.toList());
}

// ---- keycheck (Part D) ----

Uint8List kitKeycheck(Uint8List mk, String email) {
  final mac = c.Hmac(c.sha256, mk)
      .convert(utf8.encode('${kitPrefix}kcheck|${email.toLowerCase()}'));
  return Uint8List.fromList(mac.bytes.sublist(0, 16));
}

// ---- kit generation / restore ----

class KitResult {
  final String email;
  final Uint8List kitKey;
  final List<String> words;
  final List<String> codes; // formatted 14-14-14-14
  final Uint8List keycheck;
  final Uint8List file;
  KitResult(this.email, this.kitKey, this.words, this.codes, this.keycheck,
      this.file);
}

KitResult generateKit(String email, Uint8List mk,
    {Uint8List? kitKey, Uint8List? nonce, String? createdAt}) {
  final emailLc = email.toLowerCase();
  final kk = kitKey ?? _rand(kitKeyLen);
  final file =
      sealKitFile(emailLc, kk, mk, nonce: nonce, createdAt: createdAt);
  return KitResult(
      emailLc,
      kk,
      keyToWords(kk),
      [for (final c in generateCodes(kk)) formatCode(c)],
      kitKeycheck(mk, emailLc),
      file);
}

(Uint8List, Map<String, dynamic>) restoreKit(Uint8List fileBytes, String email,
    {List<String>? words, List<String>? codes}) {
  if ((words == null) == (codes == null)) {
    throw KitException('provide exactly one of words/codes');
  }
  final kk =
      words != null ? wordsToKey(words) : kitKeyFromCodes(codes!);
  return openKitFile(fileBytes, email, kk);
}

// ---- helpers ----

final Random _rng = Random.secure();
Uint8List _rand(int n) {
  final b = Uint8List(n);
  for (var i = 0; i < n; i++) {
    b[i] = _rng.nextInt(256);
  }
  return b;
}

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List _unhex(String s) {
  if (s.length.isOdd || RegExp(r'[^0-9a-fA-F]').hasMatch(s)) {
    throw KitException('bad hex');
  }
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}
