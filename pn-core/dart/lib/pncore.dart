/// pncore — PersonalNotes core in pure Dart (mirror of pncore-py).
///
/// crypto: E2EE envelope (§2/§7), merge: 3-way diff3 (§5), ulid: §8,
/// sync: client sync engine (§6) over injected Transport.
library;

export 'src/chacha_port.dart' show hChaCha20, chacha20Block, chacha20Xor;
export 'src/xchacha.dart' show XChaCha20Poly1305, XChaChaAuthError;
export 'src/hkdf.dart' show hkdfSha256, hkdfExtract, hkdfExpand;
export 'src/crypto.dart';
export 'src/sequence_matcher.dart' show SequenceMatcher, Opcode, MatchingBlock;
export 'src/merge.dart';
export 'src/gf256.dart' show gfMul, gfInv, gfEval, lagrangeAtZero;
export 'src/kit.dart';
export 'src/ulid.dart' show ulid, nowIso;
export 'src/sync.dart';
export 'src/http_transport.dart';
export 'src/disk.dart';
