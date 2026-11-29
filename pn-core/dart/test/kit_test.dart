/// Recovery Kit: shared kit_vectors.json (py-generated, D5), GF(256)
/// invariants, round-trip, tamper (test-plan pncore-dart +~10).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pncore/pncore.dart';
import 'package:test/test.dart';

String fixturesDir() => Platform.environment['PN_KIT_FIXTURE_DIR'] ??
    'test/fixtures';

String hexOf(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List unhex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

void main() {
  group('GF(2^8) invariants', () {
    test('mul: identity, zero, commutativity', () {
      for (var a = 0; a < 256; a++) {
        expect(gfMul(a, 1), a);
        expect(gfMul(a, 0), 0);
        for (final b in [0, 1, 2, 0x53, 0x7f, 0x80, 0xff]) {
          expect(gfMul(a, b), gfMul(b, a));
        }
      }
    });
    test('inv: a * a^-1 == 1 for all a != 0', () {
      for (var a = 1; a < 256; a++) {
        expect(gfMul(a, gfInv(a)), 1, reason: 'a=$a');
      }
      expect(() => gfInv(0), throwsA(isA<ArgumentError>()));
    });
    test('distributivity spot-check', () {
      for (final a in [3, 0x11, 0x9c, 0xfe]) {
        for (final b in [7, 0x2b, 0xd0]) {
          for (final cc in [5, 0x81, 0xff]) {
            expect(gfMul(a, b ^ cc), gfMul(a, b) ^ gfMul(a, cc));
          }
        }
      }
    });
    test('gfEval / lagrangeAtZero on a known linear poly', () {
      // P(x) = 0x57 ^ 0x9e*x over GF: P(0)=0x57, P(3)= 0x57 ^ gfMul(0x9e,3)
      expect(gfEval([0x57, 0x9e], 0), 0x57);
      expect(gfEval([0x57, 0x9e], 3), 0x57 ^ gfMul(0x9e, 3));
      // 4 points of that poly must interpolate back to P(0)
      final xs = [1, 2, 4, 9];
      final ys = [for (final x in xs) gfEval([0x57, 0x9e], x)];
      expect(lagrangeAtZero(xs, ys), 0x57);
    });
  });

  group('shared kit_vectors.json (py-generated)', () {
    final f = File('${fixturesDir()}/kit_vectors.json');
    test('fixture exists', () => expect(f.existsSync(), isTrue,
        reason: 'missing ${f.path} — regenerate via pncore kit.vectors_gen_kit'));
    final vectors = <Map<String, dynamic>>[];
    setUpAll(() {
      if (f.existsSync()) {
        vectors.addAll((jsonDecode(f.readAsStringSync())['vectors'] as List)
            .cast<Map<String, dynamic>>());
      }
    });

    test('every vector: salt/FK/seal/codes/recover/words/keycheck', () {
      expect(vectors.length, greaterThanOrEqualTo(1));
      for (final v in vectors) {
        final id = v['id'] as String;
        final email = v['email'] as String;
        final kitKey = unhex(v['kitKeyHex'] as String);
        // Argon2 salt + FK byte-exact
        expect(hexOf(kitArgonSalt(email)), v['argonSaltHex'], reason: id);
        expect(hexOf(kitFk(kitKey, email)), v['fkHex'], reason: id);
        // seal with fixed nonce reproduces sealedHex
        final sealed = XChaCha20Poly1305.seal(
          kitFk(kitKey, email),
          unhex(v['nonceHex'] as String),
          Uint8List.fromList(utf8.encode(v['payloadJson'] as String)),
          Uint8List.fromList([...kitMagic, ...utf8.encode(v['aadEmail'] as String)]),
        );
        expect(hexOf(sealed), v['sealedHex'], reason: id);
        // each code decodes to its (index, share)
        final shares = <int, String>{
          for (final xy in v['shareXYHex'] as List)
            int.parse(xy[0] as String, radix: 16): xy[1] as String
        };
        expect(shares.length, 12, reason: id);
        for (final code in (v['codes'] as List).cast<String>()) {
          final (x, share) = decodeCode(code);
          expect(hexOf(share), shares[x], reason: '$id code x=$x');
        }
        // any 4 codes -> KitKey
        final codes = (v['codes'] as List).cast<String>();
        expect(hexOf(kitKeyFromCodes(codes.sublist(0, 4))),
            v['kitKeyHex'], reason: id);
        expect(hexOf(kitKeyFromCodes(codes.sublist(5, 9))),
            v['kitKeyHex'], reason: id);
        expect(hexOf(unhex(v['recoveredFromCodes4Hex'] as String)),
            v['kitKeyHex'], reason: id);
        // words
        expect(keyToWords(kitKey), v['words'], reason: id);
        expect(hexOf(wordsToKey((v['words'] as List).cast<String>())),
            v['kitKeyHex'], reason: id);
        // keycheck from MK
        expect(hexOf(kitKeycheck(unhex(v['mkHex'] as String), email)),
            v['keycheckHex'], reason: id);
      }
    });

    test('full file round-trip through sealKitFile/openKitFile', () {
      for (final v in vectors) {
        final email = v['email'] as String;
        final file = sealKitFile(email, unhex(v['kitKeyHex'] as String),
            unhex(v['mkHex'] as String),
            nonce: unhex(v['nonceHex'] as String),
            createdAt: '2026-11-29T00:00:00.000Z');
        expect(file.sublist(0, 5), kitMagic, reason: v['id']);
        final sealedHex =
            hexOf(Uint8List.sublistView(file, kitHeaderLen));
        expect(sealedHex, v['sealedHex'], reason: v['id']);
        final (mk, payload) =
            openKitFile(file, email, unhex(v['kitKeyHex'] as String));
        expect(hexOf(mk), v['mkHex'], reason: v['id']);
        expect(payload['email'], email);
        expect(payload['v'], 1);
      }
    });
  });

  group('round-trip + tamper (random key)', () {
    final mk = Uint8List.fromList(List.generate(32, (i) => (i * 5 + 11) & 0xFF));
    late Uint8List kk;
    late Uint8List file;
    setUp(() {
      kk = Uint8List.fromList(List.generate(32, (i) => (i * 131 + 7) & 0xFF));
      file = sealKitFile('Rt@Example.com', kk, mk,
          nonce: Uint8List.fromList(List.filled(24, 0x33)),
          createdAt: '2026-11-29T00:00:00.000Z');
    });
    test('restore via codes and via words', () {
      final codes = generateCodes(kk);
      expect(codes.length, 12);
      for (final raw in codes) {
        expect(raw.length, 56);
      }
      expect(hexOf(restoreKit(file, 'rt@example.com', codes: codes.sublist(2, 6)).$1),
          hexOf(mk));
      expect(hexOf(restoreKit(file, 'rt@example.com', words: keyToWords(kk)).$1),
          hexOf(mk));
      expect(() => restoreKit(file, 'rt@example.com'),
          throwsA(isA<KitException>()));
    });
    test('tamper: wrong key, wrong email, header bytes, trailing byte', () {
      expect(() => openKitFile(file, 'rt@example.com',
          Uint8List(32)), throwsA(isA<KitException>()));
      expect(() => openKitFile(file, 'evil@example.com', kk),
          throwsA(isA<KitException>()));
      for (final off in [0, 5, 6, 38, 42, 43, 44, 70]) {
        final bad = Uint8List.fromList(file);
        bad[off] ^= 0x01;
        expect(() => openKitFile(bad, 'rt@example.com', kk),
            throwsA(isA<KitException>()), reason: 'offset $off');
      }
      expect(() => openKitFile(Uint8List.fromList([...file, 0]),
          'rt@example.com', kk), throwsA(isA<KitException>()));
    });
    test('code rejects: 3 codes, dup index, transposed chars, bad length', () {
      final codes = generateCodes(kk);
      expect(() => kitKeyFromCodes(codes.sublist(0, 3)),
          throwsA(isA<KitException>()));
      expect(() => kitKeyFromCodes([codes[0], codes[0], codes[1], codes[2]]),
          throwsA(isA<KitException>()));
      final swapped = codes[0].split('');
      final tmp = swapped[10];
      swapped[10] = swapped[11];
      swapped[11] = tmp;
      expect(() => decodeCode(swapped.join()),
          throwsA(isA<KitException>()));
      expect(() => decodeCode(codes[0].substring(1)),
          throwsA(isA<KitException>()));
    });
    test('code normalization case/dashes; format 14-14-14-14', () {
      final codes = generateCodes(kk);
      final messy = '  ${formatCode(codes[4].toLowerCase()).replaceAll('-', ' ')}  ';
      expect(normalizeCode(messy), codes[4]);
      expect(formatCode(codes[4]).split('-').map((g) => g.length), [14, 14, 14, 14]);
      expect(hexOf(kitKeyFromCodes([messy, ...codes.sublist(6, 9)])),
          hexOf(kk));
    });
    test('wordlist256: 256 unique sorted words, byte bijection', () {
      expect(wordlist256.length, 256);
      expect(wordlist256.toSet().length, 256);
      final sorted = [...wordlist256]..sort();
      expect(wordlist256, sorted);
      expect(wordlist256.first, 'abandon');
      expect(wordlist256.last, 'cable');
      expect(hexOf(wordsToKey(keyToWords(kk))), hexOf(kk));
      expect(() => wordsToKey([...keyToWords(kk), 'zoo']),
          throwsA(isA<KitException>()));
      expect(() => wordsToKey(List.filled(32, 'notaword')),
          throwsA(isA<KitException>()));
    });
    test('fletcher8 hand values', () {
      expect(fletcher8(const <int>[]), 0);
      expect(fletcher8(const [1, 2]), 4); // s1=1,s2=1; s1=3,s2=4
    });
  });
}
