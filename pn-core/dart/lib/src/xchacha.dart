/// XChaCha20-Poly1305 (IETF) — pure Dart, per design D2.
///
/// subkey = HChaCha20(key, nonce[0:16]);
/// ChaCha20-Poly1305(subkey, nonce' = 00000000 || nonce[16:24]) — counter 0,
/// Poly1305 key = first 32B of keystream block 0, AEAD construction per RFC 8439
/// (16B padding of AAD and ciphertext, lens block, tag XOR-hmac style).
///
/// This is the single crypto implementation used by production *and* tests.
library;

import 'dart:math';
import 'dart:typed_data';

import 'chacha_port.dart';

/// Poly1305 one-time authenticator (RFC 8439 §2.5), 32B key -> 16B tag.
Uint8List poly1305(Uint8List key, Uint8List msg) {
  // clamp r
  BigInt r = _leBytesToBigInt(key.sublist(0, 16), 16);
  r = r & BigInt.parse('0ffffffc0ffffffc0ffffffc0fffffff', radix: 16);
  final s = _leBytesToBigInt(key.sublist(16, 32), 16);
  final p = (BigInt.one << 130) - BigInt.from(5);
  var acc = BigInt.zero;
  const blockLen = 16;
  for (var off = 0; off < msg.length; off += blockLen) {
    final end = off + blockLen < msg.length ? off + blockLen : msg.length;
    final chunk = msg.sublist(off, end);
    // append 0x01 byte after the message bytes, little-endian
    final withHi = Uint8List(chunk.length + 1)..setRange(0, chunk.length, chunk);
    withHi[chunk.length] = 1;
    var n = _leBytesToBigInt(withHi, withHi.length);
    acc = ((acc + n) * r) % p;
  }
  final tag = (acc + s) & ((BigInt.one << 128) - BigInt.one);
  return _bigIntToLeBytes(tag, 16);
}

BigInt _leBytesToBigInt(Uint8List b, int len) {
  var v = BigInt.zero;
  for (var i = len - 1; i >= 0; i--) {
    v = (v << 8) | BigInt.from(b[i]);
  }
  return v;
}

Uint8List _bigIntToLeBytes(BigInt v, int len) {
  final out = Uint8List(len);
  var x = v;
  final m = BigInt.from(0xFF);
  for (var i = 0; i < len; i++) {
    out[i] = (x & m).toInt();
    x = x >> 8;
  }
  return out;
}

Uint8List _pad16(Uint8List b) {
  final rem = b.length % 16;
  if (rem == 0) return Uint8List(0);
  return Uint8List(16 - rem);
}

class XChaCha20Poly1305 {
  static final Random _rng = Random.secure();

  static Uint8List randomNonce() {
    final n = Uint8List(24);
    for (var i = 0; i < 24; i++) {
      n[i] = _rng.nextInt(256);
    }
    return n;
  }

  /// Seal: returns ciphertext || tag(16). [nonce] must be 24 bytes.
  static Uint8List seal(Uint8List key, Uint8List nonce, Uint8List plaintext,
      [Uint8List? aad]) {
    if (key.length != 32) throw ArgumentError('key must be 32 bytes');
    if (nonce.length != 24) throw ArgumentError('nonce must be 24 bytes');
    final a = aad ?? Uint8List(0);

    final subkey = hChaCha20(key, Uint8List.sublistView(nonce, 0, 16));
    final inner = Uint8List(12)
      ..setRange(4, 12, Uint8List.sublistView(nonce, 16, 24));

    final block0 = chacha20Block(subkey, 0, inner);
    final polyKey = Uint8List.sublistView(block0, 0, 32);
    final ct = chacha20Xor(subkey, 1, inner, plaintext);

    final macData = Uint8List(a.length + _pad16(a).length +
        ct.length +
        _pad16(ct).length +
        16)
      ..setRange(0, a.length, a)
      ..setRange(a.length, a.length + _pad16(a).length, _pad16(a));
    var off = a.length + _pad16(a).length;
    macData.setRange(off, off + ct.length, ct);
    off += ct.length;
    macData.setRange(off, off + _pad16(ct).length, _pad16(ct));
    off += _pad16(ct).length;
    macData.setRange(off, off + 8, _le64(a.length));
    macData.setRange(off + 8, off + 16, _le64(ct.length));

    final tag = poly1305(polyKey, macData);
    return Uint8List.fromList([...ct, ...tag]);
  }

  /// Open: input ct||tag(16). Returns plaintext or throws [XChaChaAuthError].
  static Uint8List open(Uint8List key, Uint8List nonce, Uint8List ctAndTag,
      [Uint8List? aad]) {
    if (key.length != 32) throw ArgumentError('key must be 32 bytes');
    if (nonce.length != 24) throw ArgumentError('nonce must be 24 bytes');
    if (ctAndTag.length < 16) throw XChaChaAuthError('ciphertext too short');
    final a = aad ?? Uint8List(0);
    final ct = Uint8List.sublistView(ctAndTag, 0, ctAndTag.length - 16);
    final tag = Uint8List.sublistView(ctAndTag, ctAndTag.length - 16);

    final subkey = hChaCha20(key, Uint8List.sublistView(nonce, 0, 16));
    final inner = Uint8List(12)
      ..setRange(4, 12, Uint8List.sublistView(nonce, 16, 24));

    final block0 = chacha20Block(subkey, 0, inner);
    final polyKey = Uint8List.sublistView(block0, 0, 32);

    final macData = Uint8List(a.length + _pad16(a).length +
        ct.length +
        _pad16(ct).length +
        16)
      ..setRange(0, a.length, a)
      ..setRange(a.length, a.length + _pad16(a).length, _pad16(a));
    var off = a.length + _pad16(a).length;
    macData.setRange(off, off + ct.length, ct);
    off += ct.length;
    macData.setRange(off, off + _pad16(ct).length, _pad16(ct));
    off += _pad16(ct).length;
    macData.setRange(off, off + 8, _le64(a.length));
    macData.setRange(off + 8, off + 16, _le64(ct.length));

    final expected = poly1305(polyKey, macData);
    if (!_ctEqual(expected, tag)) throw XChaChaAuthError('authentication failed');
    return chacha20Xor(subkey, 1, inner, ct);
  }

  static bool _ctEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static List<int> _le64(int v) => [
        v & 0xFF,
        (v >>> 8) & 0xFF,
        (v >>> 16) & 0xFF,
        (v >>> 24) & 0xFF,
        (v >> 32) & 0xFF,
        (v >> 40) & 0xFF,
        (v >> 48) & 0xFF,
        (v >> 56) & 0xFF,
      ];
}

class XChaChaAuthError implements Exception {
  final String message;
  XChaChaAuthError(this.message);
  @override
  String toString() => 'XChaChaAuthError: $message';
}
