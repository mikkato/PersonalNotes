/// GF(2^8) arithmetic with reduction polynomial 0x11B (x^8+x^4+x^3+x+1),
/// the same AES field used by Shamir code sharing (RECOVERY_KIT_DESIGN C1).
library;

/// Multiply two field elements (carryless shift-and-xor, reduce by 0x11B).
int gfMul(int a, int b) {
  var p = 0;
  var aa = a;
  var bb = b;
  for (var i = 0; i < 8; i++) {
    if ((bb & 1) != 0) p ^= aa;
    final hi = aa & 0x80;
    aa = (aa << 1) & 0xFF;
    if (hi != 0) aa ^= 0x1B;
    bb >>= 1;
  }
  return p;
}

/// Multiplicative inverse via a^254 (Fermat); throws on 0.
int gfInv(int a) {
  if (a == 0) throw ArgumentError('no inverse for 0 in GF(2^8)');
  var r = 1;
  var base = a;
  var e = 254;
  while (e != 0) {
    if ((e & 1) != 0) r = gfMul(r, base);
    base = gfMul(base, base);
    e >>= 1;
  }
  return r;
}

/// Evaluate P(x) for coeffs[0] + coeffs[1]*x + ... (Horner form).
int gfEval(List<int> coeffs, int x) {
  var acc = 0;
  for (var i = coeffs.length - 1; i >= 0; i--) {
    acc = gfMul(acc, x) ^ coeffs[i];
  }
  return acc;
}

/// Lagrange interpolation of coordinate values [ys] at abscissas [xs],
/// evaluated at x = 0 (the Shamir secret point, design C2).
int lagrangeAtZero(List<int> xs, List<int> ys) {
  var acc = 0;
  for (var i = 0; i < xs.length; i++) {
    var lam = 1;
    for (var m = 0; m < xs.length; m++) {
      if (m == i) continue;
      lam = gfMul(lam, gfMul(xs[m], gfInv(xs[i] ^ xs[m])));
    }
    acc ^= gfMul(lam, ys[i]);
  }
  return acc;
}
