/// HKDF-SHA256 (RFC 5869) — own helper per design freeze (§2.1: «HKDF — свой хелпер»).
library;

import 'dart:typed_data';

import 'package:pointycastle/export.dart' as pc;

Uint8List _hmacSha256(Uint8List key, Uint8List data) {
  final mac = pc.HMac(pc.SHA256Digest(), 64);
  mac.init(pc.KeyParameter(key));
  return mac.process(data);
}

Uint8List hkdfExtract(Uint8List salt, Uint8List ikm) => _hmacSha256(salt, ikm);

Uint8List hkdfExpand(Uint8List prk, Uint8List info, int length) {
  if (length > 255 * 32) {
    throw ArgumentError('HKDF output too long');
  }
  final out = Uint8List(length);
  var t = Uint8List(0);
  var off = 0;
  var counter = 1;
  while (off < length) {
    final input = Uint8List(t.length + info.length + 1)
      ..setRange(0, t.length, t)
      ..setRange(t.length, t.length + info.length, info)
      ..[t.length + info.length] = counter;
    t = _hmacSha256(prk, input);
    final take = length - off < 32 ? length - off : 32;
    out.setRange(off, off + take, t.sublist(0, take));
    off += take;
    counter++;
  }
  return out;
}

Uint8List hkdfSha256({
  required Uint8List ikm,
  required Uint8List salt,
  required Uint8List info,
  required int length,
}) =>
    hkdfExpand(hkdfExtract(salt, ikm), info, length);
