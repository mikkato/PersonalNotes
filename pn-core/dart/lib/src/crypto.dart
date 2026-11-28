/// E2EE envelope per PROTOCOL.md §1, §2, §7 — 1:1 port of pncore/crypto.py.
///
/// Canonical decisions (mirrors crypto.py docstring):
/// * Argon2id via package `argon2` Type.ID raw hash (libsodium forbidden §7).
/// * HKDF-SHA256 domain separation: salt=b"pn/mk", info=b"", 32B output.
/// * XChaCha20-Poly1305 per design D2 (pure Dart, lib/src/xchacha.dart).
/// * wrappedDEK is exactly 96 bytes: metaLen(24B BE, zero-padded) || nonce(24)
///   || DEK_ct(32) || tag(16) — self-describing sealedMeta/sealedBody split.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:argon2/argon2.dart';
import 'package:crypto/crypto.dart' as c;

import 'hkdf.dart';
import 'xchacha.dart';

// ---- KDF constants (PROTOCOL §1) ----
const String kdfPrefix = 'pn/v1|';
const int argon2M = 65536; // 64 MiB in KiB
const int argon2T = 3;
const int argon2P = 1;
const int argon2Len = 32;
const List<int> hkdfSaltBytes = [0x70, 0x6E, 0x2F, 0x6D, 0x6B]; // "pn/mk"
final Uint8List hkdfInfoBytes = Uint8List(0);

const int versionByte = 0x01;
const int nonceLen = 24;
const int keyLen = 32;
const int tagLen = 16;
const int wrappedDekLen = 24 + nonceLen + keyLen + tagLen; // 96 per §2 formula

class SealException implements Exception {
  final String message;
  SealException(this.message);
  @override
  String toString() => 'SealException: $message';
}

/// KDF_SALT = SHA256("pn/v1|" + lowercase(email)) — 32 bytes.
Uint8List kdfSalt(String email) =>
    Uint8List.fromList(c.sha256.convert(utf8.encode('$kdfPrefix${email.toLowerCase()}')).bytes);

Uint8List argon2idRaw(Uint8List password, Uint8List salt) {
  // package argon2 1.0.1 (BC-ported generator); Argon2id, v1.3,
  // m=65536 KiB, t=3, p=1, 32B — same as argon2-cffi hash_secret_raw(Type.ID).
  final gen = Argon2BytesGenerator();
  gen.init(Argon2Parameters(
    Argon2Parameters.ARGON2_id,
    salt,
    iterations: argon2T,
    memory: argon2M,
    lanes: argon2P,
    version: Argon2Parameters.ARGON2_VERSION_13,
  ));
  final out = Uint8List(argon2Len);
  gen.generateBytes(password, out);
  return out;
}

/// Master key per §1: HKDF-SHA256(ikm=Argon2id(pw, KDF_SALT), salt='pn/mk').
Uint8List mkFromPassword(String email, String password) {
  final ikm = argon2idRaw(Uint8List.fromList(utf8.encode(password)), kdfSalt(email));
  return hkdfSha256(ikm: ikm, salt: Uint8List.fromList(hkdfSaltBytes),
      info: hkdfInfoBytes, length: argon2Len);
}

// ---- AEAD helpers ----

Uint8List xsecretboxSeal(Uint8List key, Uint8List nonce, Uint8List plaintext,
        [Uint8List? aad]) =>
    XChaCha20Poly1305.seal(key, nonce, plaintext, aad);

Uint8List xsecretboxOpen(Uint8List key, Uint8List nonce, Uint8List ctAndTag,
        [Uint8List? aad]) =>
    XChaCha20Poly1305.open(key, nonce, ctAndTag, aad);

final Random _rng = Random.secure();

Uint8List _rand(int n) {
  final b = Uint8List(n);
  for (var i = 0; i < n; i++) {
    b[i] = _rng.nextInt(256);
  }
  return b;
}

// ---- canonical JSON (json.dumps(ensure_ascii=False, separators=(',',':'), sort_keys=True)) ----

/// String escaping identical to Python json.dumps(ensure_ascii=False).
String _pyJsonEscape(String s) {
  final sb = StringBuffer('"');
  for (final r in s.runes) {
    switch (r) {
      case 0x22:
        sb.write(r'\"');
      case 0x5C:
        sb.write(r'\\');
      case 0x08:
        sb.write(r'\b');
      case 0x09:
        sb.write(r'\t');
      case 0x0A:
        sb.write(r'\n');
      case 0x0C:
        sb.write(r'\f');
      case 0x0D:
        sb.write(r'\r');
      default:
        if (r < 0x20) {
          sb.write('\\u');
          sb.write(r.toRadixString(16).padLeft(4, '0'));
        } else {
          sb.writeCharCode(r);
        }
    }
  }
  sb.write('"');
  return sb.toString();
}

int _cmpRunes(String a, String b) {
  final ar = a.runes.toList();
  final br = b.runes.toList();
  for (var i = 0; i < ar.length && i < br.length; i++) {
    if (ar[i] != br[i]) return ar[i] - br[i];
  }
  return ar.length - br.length;
}

/// Compact JSON with sorted object keys, ensure_ascii=False — byte-identical to
/// Python json.dumps(obj, ensure_ascii=False, separators=(',',':'), sort_keys=True)
/// for str/int/bool/null/list/map values.
String canonicalJsonEncode(Object? v) {
  if (v == null) return 'null';
  if (v is bool) return v ? 'true' : 'false';
  if (v is int) return v.toString();
  if (v is String) return _pyJsonEscape(v);
  if (v is List) {
    return '[${v.map(canonicalJsonEncode).join(',')}]';
  }
  if (v is Map) {
    final keys = v.keys.cast<String>().toList()..sort(_cmpRunes);
    final parts = [for (final k in keys) '${_pyJsonEscape(k)}:${canonicalJsonEncode(v[k])}'];
    return '{${parts.join(',')}}';
  }
  throw UnsupportedError('canonicalJsonEncode: unsupported ${v.runtimeType}');
}

// ---- envelope ----

/// Encrypt a note into the §2 envelope; returns canonical base64 (with padding).
String sealNote(String itemId, Uint8List mk, String text, Object metaJson) {
  if (mk.length != keyLen) throw SealException('master key must be 32 bytes');
  final aadBase = Uint8List.fromList(ascii.encode(itemId));
  final metaBytes = Uint8List.fromList(utf8.encode(metaJson is String
      ? metaJson
      : canonicalJsonEncode(metaJson as Map)));
  final bodyBytes =
      Uint8List.fromList(utf8.encode(canonicalJsonEncode({'text': text})));

  final dek = _rand(keyLen);
  final wNonce = _rand(nonceLen);
  final dekCt = xsecretboxSeal(mk, wNonce, dek, _aad(aadBase, 'dek'));
  final mNonce = _rand(nonceLen);
  final sealedMeta = Uint8List.fromList([
    ...mNonce,
    ...xsecretboxSeal(dek, mNonce, metaBytes, _aad(aadBase, 'meta')),
  ]);
  final bNonce = _rand(nonceLen);
  final sealedBody = Uint8List.fromList([
    ...bNonce,
    ...xsecretboxSeal(dek, bNonce, bodyBytes, _aad(aadBase, 'body')),
  ]);

  final wrappedDek = Uint8List(24)
    ..buffer.asByteData().setUint64(16, sealedMeta.length, Endian.big);
  // metaLen fits in 8 bytes in practice; upper 16 bytes stay zero (BE zero-pad)
  assert(wrappedDek.length == 24);
  final wrapped = Uint8List.fromList([...wrappedDek, ...wNonce, ...dekCt]);
  assert(wrapped.length == wrappedDekLen);
  final envelope = Uint8List.fromList(
      [versionByte, ...wrapped, ...sealedMeta, ...sealedBody]);
  return base64.encode(envelope);
}

Uint8List _aad(Uint8List aadBase, String suffix) =>
    Uint8List.fromList([...aadBase, ...ascii.encode(suffix)]);

({String text, Map meta}) unsealNote(String itemId, Uint8List mk, String envelopeB64) {
  final (meta, body) = _unsealSegments(itemId, mk, envelopeB64);
  if (body['text'] == null || !body.containsKey('text')) {
    throw SealException('bad body json');
  }
  return (text: body['text'] as String, meta: meta);
}

/// Shared §2 envelope decode → (meta dict, body dict); SealException on any tamper.
(Map, Map) _unsealSegments(String itemId, Uint8List mk, String envelopeB64) {
  Uint8List env;
  try {
    env = base64.decode(envelopeB64);
  } on FormatException catch (e) {
    throw SealException('bad base64: $e');
  }
  if (env.length < 1 + wrappedDekLen + 2 * (nonceLen + tagLen) ||
      env[0] != versionByte) {
    throw SealException('bad envelope header');
  }
  final aadBase = Uint8List.fromList(ascii.encode(itemId));
  final wrapped = Uint8List.sublistView(env, 1, 1 + wrappedDekLen);
  final metaLen = wrapped.buffer
      .asByteData()
      .getUint64(wrapped.offsetInBytes + 16, Endian.big);
  final wNonce = Uint8List.sublistView(wrapped, 24, 24 + nonceLen);
  Uint8List dek;
  try {
    dek = xsecretboxOpen(mk, wNonce,
        Uint8List.sublistView(wrapped, 24 + nonceLen), _aad(aadBase, 'dek'));
  } catch (e) {
    throw SealException('wrappedDEK auth failed');
  }
  final rest = Uint8List.sublistView(env, 1 + wrappedDekLen);
  // MINOR-1: on the 64-bit VM getUint64 wraps to a negative int for
  // metaLen >= 2^63 (corrupted header); validate explicitly so a bad header
  // raises SealException instead of RangeError inside sublistView.
  if (metaLen < 0 || metaLen > rest.length) {
    throw SealException('truncated envelope');
  }
  final sealedMeta = Uint8List.sublistView(rest, 0, metaLen);
  final sealedBody = Uint8List.sublistView(rest, metaLen);
  if (sealedMeta.length < nonceLen + tagLen || sealedBody.length < nonceLen + tagLen) {
    throw SealException('segment too short');
  }
  Uint8List metaBytes;
  Uint8List bodyBytes;
  try {
    metaBytes = xsecretboxOpen(dek, Uint8List.sublistView(sealedMeta, 0, nonceLen),
        Uint8List.sublistView(sealedMeta, nonceLen), _aad(aadBase, 'meta'));
    bodyBytes = xsecretboxOpen(dek, Uint8List.sublistView(sealedBody, 0, nonceLen),
        Uint8List.sublistView(sealedBody, nonceLen), _aad(aadBase, 'body'));
  } catch (e) {
    throw SealException('meta/body auth failed');
  }
  final meta = jsonDecode(utf8.decode(metaBytes)) as Map;
  final body = jsonDecode(utf8.decode(bodyBytes));
  if (body is! Map) throw SealException('bad body json');
  return (meta, body);
}

/// Same §2 envelope, body {"name":...,"index":int} → dict (PAT_MCP_DESIGN §5.1).
Map unsealTagFolder(String itemId, Uint8List mk, String envelopeB64) {
  final (_, body) = _unsealSegments(itemId, mk, envelopeB64);
  if (!body.containsKey('name')) throw SealException('bad tagfolder body json');
  return body;
}

/// Test helper: build a tag/folder envelope (body = {"name","index"}) exactly as
/// the §2 wire format prescribes (sealNote always seals {"text":...}).
String sealTagFolder(String itemId, Uint8List mk, Map body, Map meta) {
  if (mk.length != keyLen) throw SealException('master key must be 32 bytes');
  final aadBase = Uint8List.fromList(ascii.encode(itemId));
  final metaBytes = Uint8List.fromList(utf8.encode(canonicalJsonEncode(meta)));
  final bodyBytes = Uint8List.fromList(utf8.encode(canonicalJsonEncode(body)));
  final dek = _rand(keyLen);
  final wNonce = _rand(nonceLen);
  final dekCt = xsecretboxSeal(mk, wNonce, dek, _aad(aadBase, 'dek'));
  final mNonce = _rand(nonceLen);
  final sealedMeta = Uint8List.fromList([
    ...mNonce,
    ...xsecretboxSeal(dek, mNonce, metaBytes, _aad(aadBase, 'meta')),
  ]);
  final bNonce = _rand(nonceLen);
  final sealedBody = Uint8List.fromList([
    ...bNonce,
    ...xsecretboxSeal(dek, bNonce, bodyBytes, _aad(aadBase, 'body')),
  ]);
  final wrappedLen = Uint8List(24)
    ..buffer.asByteData().setUint64(16, sealedMeta.length, Endian.big);
  final wrapped = Uint8List.fromList([...wrappedLen, ...wNonce, ...dekCt]);
  assert(wrapped.length == wrappedDekLen);
  return base64.encode(
      Uint8List.fromList([versionByte, ...wrapped, ...sealedMeta, ...sealedBody]));
}
