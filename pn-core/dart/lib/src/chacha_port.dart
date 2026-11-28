/// ChaCha20 core: quarter-round, block function, raw keystream XOR.
///
/// Pure Dart, RFC 8439 semantics: 32-bit little-endian words, 96-bit nonce +
/// 32-bit counter layout (used by XChaCha after HChaCha20), and the
/// 128-bit-nonce layout needed by HChaCha20 itself.
library;

import 'dart:typed_data';

const List<int> _sigma = [
  0x61707865, 0x3320646e, 0x79622d32, 0x6b206574, //
];

int _rotl32(int x, int n) => ((x << n) & 0xFFFFFFFF) | (x >>> (32 - n));

void _quarterRound(List<int> s, int a, int b, int c, int d) {
  s[a] = (s[a] + s[b]) & 0xFFFFFFFF;
  s[d] = _rotl32(s[d] ^ s[a], 16);
  s[c] = (s[c] + s[d]) & 0xFFFFFFFF;
  s[b] = _rotl32(s[b] ^ s[c], 12);
  s[a] = (s[a] + s[b]) & 0xFFFFFFFF;
  s[d] = _rotl32(s[d] ^ s[a], 8);
  s[c] = (s[c] + s[d]) & 0xFFFFFFFF;
  s[b] = _rotl32(s[b] ^ s[c], 7);
}

/// 20-round (10 double-round) ChaCha state transform.
/// [nonceWords] placed starting at [nonceStart] (13 for ChaCha20 ietf layout
/// with counter at s[12]; 12 for HChaCha20's 128-bit-nonce layout).
/// HChaCha20 requires the raw state WITHOUT the initial-state feed-forward
/// (feedForward=false); ChaCha20 keystream blocks require it (true).
List<int> _chacha20Core(Uint8List key, int counter, List<int> nonceWords,
    {int nonceStart = 13, bool feedForward = true}) {
  assert(key.length == 32);
  final s = List<int>.filled(16, 0);
  s[0] = _sigma[0];
  s[1] = _sigma[1];
  s[2] = _sigma[2];
  s[3] = _sigma[3];
  for (var i = 0; i < 8; i++) {
    s[4 + i] = key[4 * i] |
        (key[4 * i + 1] << 8) |
        (key[4 * i + 2] << 16) |
        (key[4 * i + 3] << 24);
  }
  if (nonceStart == 13) s[12] = counter & 0xFFFFFFFF;
  for (var i = 0; i < nonceWords.length; i++) {
    s[nonceStart + i] = nonceWords[i];
  }
  final x = List<int>.from(s);
  for (var r = 0; r < 10; r++) {
    _quarterRound(x, 0, 4, 8, 12);
    _quarterRound(x, 1, 5, 9, 13);
    _quarterRound(x, 2, 6, 10, 14);
    _quarterRound(x, 3, 7, 11, 15);
    _quarterRound(x, 0, 5, 10, 15);
    _quarterRound(x, 1, 6, 11, 12);
    _quarterRound(x, 2, 7, 8, 13);
    _quarterRound(x, 3, 4, 9, 14);
  }
  if (feedForward) {
    for (var i = 0; i < 16; i++) {
      x[i] = (x[i] + s[i]) & 0xFFFFFFFF;
    }
  }
  return x;
}

List<int> _wordsFromBytesLE(Uint8List b) {
  assert(b.length % 4 == 0);
  return [
    for (var i = 0; i < b.length; i += 4)
      b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24),
  ];
}

Uint8List _le32(int v) =>
    Uint8List.fromList([v & 0xFF, (v >>> 8) & 0xFF, (v >>> 16) & 0xFF, (v >>> 24) & 0xFF]);

/// One raw ChaCha20 keystream block (64B) at [counter] with 12B [nonce].
Uint8List chacha20Block(Uint8List key, int counter, Uint8List nonce12) {
  final x = _chacha20Core(key, counter, _wordsFromBytesLE(nonce12));
  final out = Uint8List(64);
  for (var i = 0; i < 16; i++) {
    out.setRange(4 * i, 4 * i + 4, _le32(x[i]));
  }
  return out;
}

/// HChaCha20: 256-bit subkey from 256-bit key + 128-bit nonce (no feed-forward,
/// output = words 0..3 || 12..15). Used as the XChaCha subkey derivation.
Uint8List hChaCha20(Uint8List key, Uint8List nonce16) {
  final x = _chacha20Core(key, 0, _wordsFromBytesLE(nonce16),
      nonceStart: 12, feedForward: false);
  final out = Uint8List(32);
  for (var i = 0; i < 4; i++) {
    out.setRange(4 * i, 4 * i + 4, _le32(x[i]));
  }
  for (var i = 0; i < 4; i++) {
    out.setRange(16 + 4 * i, 16 + 4 * i + 4, _le32(x[12 + i]));
  }
  return out;
}

/// XOR [input] with ChaCha20 keystream starting at [startCounter].
Uint8List chacha20Xor(Uint8List key, int startCounter, Uint8List nonce12, Uint8List input) {
  final out = Uint8List(input.length);
  var counter = startCounter;
  for (var off = 0; off < input.length; off += 64) {
    final block = chacha20Block(key, counter++, nonce12);
    final end = off + 64 < input.length ? off + 64 : input.length;
    for (var i = off; i < end; i++) {
      out[i] = input[i] ^ block[i - off];
    }
  }
  return out;
}
