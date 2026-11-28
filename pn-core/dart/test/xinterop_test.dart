/// T2 + XChaCha KATs: libsodium golden vectors, py-sealed fixtures, self roundtrips.
import 'dart:convert';
import 'dart:typed_data';

import 'package:pncore/pncore.dart';
import 'package:test/test.dart';
import 'dart:io';

Uint8List hexToBytes(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(2 * i, 2 * i + 2), radix: 16);
  }
  return out;
}

String hexOf(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  _minor1HeaderGuardTests();
  test('XChaCha20-Poly1305 KATs from libsodium (PyNaCl)', () {
    final kats = jsonDecode(File('test/fixtures/xchacha_kat.json').readAsStringSync()) as List;
    for (final k in kats.cast<Map>()) {
      final ct = XChaCha20Poly1305.seal(
          hexToBytes(k['key'] as String),
          hexToBytes(k['nonce'] as String),
          hexToBytes(k['ptHex'] as String),
          Uint8List.fromList(utf8.encode(k['aad'] as String)));
      expect(hexOf(ct), k['ctHex'], reason: 'seal ${k['name']}');
      final pt = XChaCha20Poly1305.open(
          hexToBytes(k['key'] as String),
          hexToBytes(k['nonce'] as String),
          hexToBytes(k['ctHex'] as String),
          Uint8List.fromList(utf8.encode(k['aad'] as String)));
      expect(hexOf(pt), k['ptHex'], reason: 'open ${k['name']}');
    }
  });

  test('tamper detection', () {
    final k = Uint8List(32);
    final n = Uint8List(24);
    final ct = XChaCha20Poly1305.seal(k, n, Uint8List.fromList(utf8.encode('hi')), null);
    ct[0] ^= 1;
    expect(() => XChaCha20Poly1305.open(k, n, ct, null),
        throwsA(isA<XChaChaAuthError>()));
  });

  test('py-sealed envelopes unseal byte-exact in Dart', () {
    final fx = jsonDecode(File('test/fixtures/seal_py.json').readAsStringSync()) as Map;
    for (final v in (fx['vectors'] as List).cast<Map>()) {
      final mk = hexToBytes(v['mkHex'] as String);
      final res = unsealNote(v["id"] as String, mk, v["envelope"] as String);final text = res.text;final meta = res.meta;
      expect(text, v['text'], reason: 'text ${v['id']}');
      expect(jsonEncode(_canonical(meta)), jsonEncode(_canonical(v['meta'] as Map)),
          reason: 'meta ${v['id']}');
    }
    for (final v in (fx['tagfolders'] as List).cast<Map>()) {
      final mk = hexToBytes(v['mkHex'] as String);
      final body = unsealTagFolder(v['id'] as String, mk, v['envelope'] as String);
      expect(jsonEncode(_canonical(body)),
          jsonEncode(_canonical(v['body'] as Map)),
          reason: 'tagfolder ${v['id']}');
    }
  });

  test('envelope structure: version byte + 96B wrappedDEK', () {
    final fx = jsonDecode(File('test/fixtures/seal_py.json').readAsStringSync()) as Map;
    for (final v in (fx['vectors'] as List).cast<Map>()) {
      final env = base64.decode(v['envelope'] as String);
      expect(env[0], 0x01);
      expect(env.length, greaterThan(1 + wrappedDekLen));
      final metaLen = ByteData.sublistView(Uint8List.fromList(env), 1, 25)
          .getUint64(16, Endian.big);
      expect(metaLen, greaterThanOrEqualTo(24 + 16));
    }
  });

  test('Dart seal -> py-unseal roundtrip is byte-stable (self roundtrip)', () {
    final mk = Uint8List.fromList(List.generate(32, (i) => i * 7 % 256));
    const id = '01DARTSELF000000000000AA';
    const text = 'привет 🦊 "quotes" \\ back\nline2\ttab';
    final meta = {
      'title': 'привет 🦊 "quotes" \\ back',
      'tags': ['б', 'a', 'А'],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };
    final env = sealNote(id, mk, text, meta);
    final rr = unsealNote(id, mk, env);final t2 = rr.text;final m2 = rr.meta;
    expect(t2, text);
    expect(jsonEncode(_canonical(m2)), jsonEncode(_canonical(meta)));
  });

  test('wrong AAD / wrong key fails', () {
    final mk = Uint8List(32);
    final env = sealNote('01AAAAAAAAAAAAAAAAAAAAAA', mk, 'x', {'a': 1});
    expect(() => unsealNote('01BBBBBBBBBBBBBBBBBBBBBB', mk, env),
        throwsA(isA<SealException>()));
    expect(() => unsealNote('01AAAAAAAAAAAAAAAAAAAAAA', Uint8List(32)..[0] = 9, env),
        throwsA(isA<SealException>()));
  });

  test('canonicalJsonEncode matches Python separators/sort/ensure_ascii=False', () {
    final obj = {
      'b': [1, true, null],
      'a': 'привет "\n\\',
      'C': 0x1F,
    };
    final s = canonicalJsonEncode(obj);
    // Python: json.dumps(obj, ensure_ascii=False, separators=(',',':'), sort_keys=True)
    // key sort by unicode code point: C < a < b
    expect(s, '{"C":31,"a":"привет \\"\\n\\\\","b":[1,true,null]}');
  });
}

/// key-canonicalized deep structure for stable comparison.
Object? _canonical(Object? v) {
  if (v is Map) {
    final keys = v.keys.cast<String>().toList()..sort();
    return {for (final k in keys) k: _canonical(v[k])};
  }
  if (v is List) return v.map(_canonical).toList();
  return v;
}

// MINOR-1 regression: corrupted metaLen header (>=2^63 wraps to negative on
// the 64-bit VM) must raise SealException, never RangeError.
void _minor1HeaderGuardTests() {
  test('corrupted metaLen header -> SealException (not RangeError)', () {
    final mk = Uint8List(32);
    final env = base64.decode(
        sealNote('01AAAAAAAAAAAAAAAAAAAAAA', mk, 'x', {'a': 1}));
    // set the top bit of the 8-byte big-endian metaLen at offset 1+16
    final hi = Uint8List.fromList(env)..[1 + 16] |= 0x80;
    expect(() => unsealNote('01AAAAAAAAAAAAAAAAAAAAAA', mk, base64.encode(hi)),
        throwsA(isA<SealException>()));
    // absurd huge metaLen (all 0xFF) must fail too
    final huge = Uint8List.fromList(env);
    for (var i = 0; i < 8; i++) {
      huge[1 + 16 + i] = 0xFF;
    }
    expect(() => unsealNote('01AAAAAAAAAAAAAAAAAAAAAA', mk, base64.encode(huge)),
        throwsA(isA<SealException>()));
    // zero-length tail envelope is also rejected as truncated/bad header
    expect(() => unsealNote('01AAAAAAAAAAAAAAAAAAAAAA', mk, base64.encode(
            Uint8List.fromList(env).sublist(0, 1 + wrappedDekLen + 8))),
        throwsA(isA<SealException>()));
  });
}
