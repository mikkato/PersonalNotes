/// ULID + now_iso per PROTOCOL §8 — port of pncore/sync.py helpers.
library;

import 'dart:math';

const String _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
final Random _rng = Random.secure();

/// Crockford base32 ULID, 26 chars uppercase (§8); value = (ts<<80)|rand(10B).
String ulid({int? tsMs}) {
  final t = tsMs ?? DateTime.now().millisecondsSinceEpoch;
  // 80-bit random part via BigInt (Dart ints are 64-bit).
  var rand = BigInt.zero;
  for (var i = 0; i < 10; i++) {
    rand = (rand << 8) | BigInt.from(_rng.nextInt(256));
  }
  final val = (BigInt.from(t) << 80) | rand;
  final mask = BigInt.from(31);
  final sb = StringBuffer();
  for (var k = 0; k < 26; k++) {
    final idx = ((val >> (125 - 5 * k)) & mask).toInt();
    sb.write(_alphabet[idx]);
  }
  return sb.toString();
}

/// ISO8601 UTC with milliseconds: `%Y-%m-%dT%H:%M:%S.%3NZ`.
String nowIso() {
  final dt = DateTime.now().toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  String three(int v) => v.toString().padLeft(3, '0');
  return '${dt.year.toString().padLeft(4, '0')}-${two(dt.month)}-${two(dt.day)}'
      'T${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}.${three(dt.millisecond)}Z';
}
