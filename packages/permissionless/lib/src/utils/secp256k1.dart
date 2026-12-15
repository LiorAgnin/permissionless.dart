import 'dart:math' as math;
import 'dart:typed_data';

import '../types/hex.dart';

/// Prime field modulus `p = 2^256 - 2^32 - 977` for secp256k1.
final BigInt _p = BigInt.parse(
  'fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f',
  radix: 16,
);

/// Curve subgroup order `n` for secp256k1.
final BigInt _n = BigInt.parse(
  'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
  radix: 16,
);

/// Half of the curve order `floor(n / 2)` used for EIP-2 low-`s` normalization.
final BigInt _halfN = _n >> 1;

/// Generator `G` affine x-coordinate.
final BigInt _gx = BigInt.parse(
  '79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798',
  radix: 16,
);

/// Generator `G` affine y-coordinate.
final BigInt _gy = BigInt.parse(
  '483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8',
  radix: 16,
);

final BigInt _two = BigInt.from(2);
final BigInt _three = BigInt.from(3);
final BigInt _eight = BigInt.from(8);

/// Parses a hex-encoded secp256k1 private key (with or without `0x`) into a
/// validated scalar in `[1, n - 1]`.
BigInt parseSecp256k1PrivateKey(String privateKeyHex) {
  final bytes = Hex.decode(privateKeyHex);
  final key = _bytesToBigInt(bytes);
  _validatePrivateKey(key);
  return key;
}

/// Derives the 64-byte uncompressed secp256k1 public key (`x || y`, without
/// the `0x04` prefix) for [privateKey].
Uint8List secp256k1PublicKey(BigInt privateKey) {
  _validatePrivateKey(privateKey);
  final point = _scalarMultBase(_bigIntTo32Bytes(privateKey));
  final out = Uint8List(64);
  _writeBigInt32(point.x, out, 0);
  _writeBigInt32(point.y, out, 32);
  return out;
}

/// Signs a 32-byte [messageHash] with [privateKey] using RFC 6979
/// deterministic ECDSA (HMAC-SHA256) and EIP-2 low-`s` canonicalization.
///
/// Returns `(r, s, v)` where `v` is `recId + 27` (27 or 28 for standard
/// signatures, matching Ethereum and `web3dart.sign`).
({BigInt r, BigInt s, int v}) secp256k1Sign(
  Uint8List messageHash,
  BigInt privateKey,
) {
  _validatePrivateKey(privateKey);

  // RFC 6979 Section 2.3.2 (bits2int) and Section 2.3.4 (bits2octets).
  var z = _bytesToBigInt(messageHash);
  final extraBits = messageHash.length * 8 - 256;
  if (extraBits > 0) {
    z = z >> extraBits;
  }

  final xOctets = _bigIntTo32Bytes(privateKey);
  final h1Octets = _bigIntTo32Bytes(z % _n);

  // RFC 6979 Section 3.2 initialization.
  var vBytes = Uint8List(32)..fillRange(0, 32, 0x01);
  var kBytes = Uint8List(32); // 32 zero bytes

  final seed = Uint8List(97)
    ..setRange(0, 32, vBytes)
    ..[32] = 0x00
    ..setRange(33, 65, xOctets)
    ..setRange(65, 97, h1Octets);

  kBytes = _hmacSha256(kBytes, seed);
  vBytes = _hmacSha256(kBytes, vBytes);

  seed
    ..setRange(0, 32, vBytes)
    ..[32] = 0x01;
  kBytes = _hmacSha256(kBytes, seed);
  vBytes = _hmacSha256(kBytes, vBytes);

  // RFC 6979 Section 3.2 step h: candidate k generation loop.
  final retryBuf = Uint8List(33);
  for (;;) {
    // For secp256k1 + SHA-256, qlen == hlen == 256 bits, so a single HMAC
    // output fills T directly.
    vBytes = _hmacSha256(kBytes, vBytes);
    final k = _bytesToBigInt(vBytes);

    if (k > BigInt.zero && k < _n) {
      final point = _scalarMultBase(vBytes);
      final r = point.x % _n;
      if (r != BigInt.zero) {
        var s = (k.modInverse(_n) * (z + r * privateKey)) % _n;
        if (s != BigInt.zero) {
          var recId = (point.y.isOdd ? 1 : 0) | (point.x >= _n ? 2 : 0);
          if (s > _halfN) {
            s = _n - s;
            recId ^= 1;
          }
          return (r: r, s: s, v: recId + 27);
        }
      }
    }

    retryBuf
      ..setRange(0, 32, vBytes)
      ..[32] = 0x00;
    kBytes = _hmacSha256(kBytes, retryBuf);
    vBytes = _hmacSha256(kBytes, vBytes);
  }
}

void _validatePrivateKey(BigInt privateKey) {
  if (privateKey <= BigInt.zero || privateKey >= _n) {
    throw ArgumentError.value(
      privateKey,
      'privateKey',
      'must be in the range [1, n - 1]',
    );
  }
}

// ---------------------------------------------------------------------------
// Precomputed 4-bit signed fixed-base table for generator G
// ---------------------------------------------------------------------------
//
// Each 256-bit scalar is decomposed into 64 signed 4-bit digits in [-8, 7]
// plus an optional final carry at 2^256. Storing multiples 1..8 for each of
// the 64 windows plus 2^256 * G requires 513 affine points total.
//
// Computing k * G needs zero point doublings and at most 65 mixed
// Jacobian-affine additions, plus a single modular inversion at the end.

const int _windowCount = 64;
const int _multiplesPerWindow = 8;
const int _tableSize = _windowCount * _multiplesPerWindow + 1;

final ({List<BigInt> xs, List<BigInt> ys}) _baseTable = _buildBaseTable();

({List<BigInt> xs, List<BigInt> ys}) _buildBaseTable() {
  final rawX = List<BigInt>.filled(_tableSize, BigInt.zero);
  final rawY = List<BigInt>.filled(_tableSize, BigInt.zero);
  final rawZ = List<BigInt>.filled(_tableSize, BigInt.zero);

  var base = (x: _gx, y: _gy, z: BigInt.one);

  for (var w = 0; w < _windowCount; w++) {
    final p1 = base;
    final p2 = _jacobianDouble(p1);
    final p3 = _jacobianAdd(p2, p1);
    final p4 = _jacobianDouble(p2);
    final p5 = _jacobianAdd(p4, p1);
    final p6 = _jacobianDouble(p3);
    final p7 = _jacobianAdd(p6, p1);
    final p8 = _jacobianDouble(p4);

    final offset = w * _multiplesPerWindow;
    final pts = [p1, p2, p3, p4, p5, p6, p7, p8];
    for (var m = 0; m < _multiplesPerWindow; m++) {
      rawX[offset + m] = pts[m].x;
      rawY[offset + m] = pts[m].y;
      rawZ[offset + m] = pts[m].z;
    }

    // Advance base by 16x for the next 4-bit window.
    base = _jacobianDouble(p8);
  }

  // Entry 512 holds 2^256 * G for the top signed-digit carry.
  rawX[_tableSize - 1] = base.x;
  rawY[_tableSize - 1] = base.y;
  rawZ[_tableSize - 1] = base.z;

  // Montgomery's batch inversion converts all 513 Jacobian points to affine
  // coordinates using a single modInverse.
  final products = List<BigInt>.filled(_tableSize, BigInt.one);
  products[0] = rawZ[0];
  for (var i = 1; i < _tableSize; i++) {
    products[i] = (products[i - 1] * rawZ[i]) % _p;
  }

  var inv = products[_tableSize - 1].modInverse(_p);
  final xs = List<BigInt>.filled(_tableSize, BigInt.zero);
  final ys = List<BigInt>.filled(_tableSize, BigInt.zero);

  for (var i = _tableSize - 1; i >= 0; i--) {
    final zInv = i == 0 ? inv : (inv * products[i - 1]) % _p;
    inv = (inv * rawZ[i]) % _p;
    final zInv2 = (zInv * zInv) % _p;
    final zInv3 = (zInv2 * zInv) % _p;
    xs[i] = (rawX[i] * zInv2) % _p;
    ys[i] = (rawY[i] * zInv3) % _p;
  }

  return (xs: xs, ys: ys);
}

/// Computes `k * G` in affine coordinates where [scalarBytes] is a 32-byte
/// big-endian integer in `[1, n - 1]`.
({BigInt x, BigInt y}) _scalarMultBase(Uint8List scalarBytes) {
  final table = _baseTable;
  final xs = table.xs;
  final ys = table.ys;

  var acc = (x: BigInt.zero, y: BigInt.zero, z: BigInt.zero);
  var carry = 0;

  for (var w = 0; w < _windowCount; w++) {
    final byte = scalarBytes[31 - (w >> 1)];
    final nibble = w.isEven ? (byte & 0x0f) : (byte >> 4);
    var digit = nibble + carry;
    if (digit >= 8) {
      digit -= 16;
      carry = 1;
    } else {
      carry = 0;
    }

    if (digit != 0) {
      final absDigit = digit < 0 ? -digit : digit;
      final idx = w * _multiplesPerWindow + (absDigit - 1);
      final ax = xs[idx];
      final ay = digit < 0 ? _p - ys[idx] : ys[idx];
      acc = _jacobianAddAffine(acc, ax, ay);
    }
  }

  if (carry != 0) {
    acc = _jacobianAddAffine(acc, xs[_tableSize - 1], ys[_tableSize - 1]);
  }

  final zInv = acc.z.modInverse(_p);
  final zInv2 = (zInv * zInv) % _p;
  final zInv3 = (zInv2 * zInv) % _p;
  return (x: (acc.x * zInv2) % _p, y: (acc.y * zInv3) % _p);
}

// ---------------------------------------------------------------------------
// Jacobian curve arithmetic for y^2 = x^3 + 7 (mod p), where a = 0
// ---------------------------------------------------------------------------

typedef _JacobianPoint = ({BigInt x, BigInt y, BigInt z});

final _JacobianPoint _infinity = (
  x: BigInt.zero,
  y: BigInt.zero,
  z: BigInt.zero,
);

/// Point doubling in Jacobian coordinates for `a = 0`.
_JacobianPoint _jacobianDouble(_JacobianPoint pt) {
  if (pt.z == BigInt.zero || pt.y == BigInt.zero) return _infinity;

  final xx = (pt.x * pt.x) % _p;
  final yy = (pt.y * pt.y) % _p;
  final yyyy = (yy * yy) % _p;
  final s = ((pt.x * yy) << 2) % _p;
  final m = (_three * xx) % _p;
  final x3 = (m * m - _two * s) % _p;
  final y3 = (m * (s - x3) - _eight * yyyy) % _p;
  final z3 = ((pt.y * pt.z) << 1) % _p;

  return (x: x3, y: y3, z: z3);
}

/// Mixed addition: Jacobian [pt] + affine `(ax, ay)`.
_JacobianPoint _jacobianAddAffine(_JacobianPoint pt, BigInt ax, BigInt ay) {
  if (pt.z == BigInt.zero) {
    return (x: ax, y: ay, z: BigInt.one);
  }

  final z1z1 = (pt.z * pt.z) % _p;
  final u2 = (ax * z1z1) % _p;
  final s2 = (ay * pt.z * z1z1) % _p;
  final h = (u2 - pt.x) % _p;
  final r = (s2 - pt.y) % _p;

  if (h == BigInt.zero) {
    if (r == BigInt.zero) return _jacobianDouble(pt);
    return _infinity;
  }

  final hh = (h * h) % _p;
  final hhh = (h * hh) % _p;
  final v = (pt.x * hh) % _p;
  final x3 = (r * r - hhh - _two * v) % _p;
  final y3 = (r * (v - x3) - pt.y * hhh) % _p;
  final z3 = (pt.z * h) % _p;

  return (x: x3, y: y3, z: z3);
}

/// Full Jacobian-Jacobian point addition (used during base table build).
_JacobianPoint _jacobianAdd(_JacobianPoint p1, _JacobianPoint p2) {
  if (p1.z == BigInt.zero) return p2;
  if (p2.z == BigInt.zero) return p1;

  final z1z1 = (p1.z * p1.z) % _p;
  final z2z2 = (p2.z * p2.z) % _p;
  final u1 = (p1.x * z2z2) % _p;
  final u2 = (p2.x * z1z1) % _p;
  final s1 = (p1.y * p2.z * z2z2) % _p;
  final s2 = (p2.y * p1.z * z1z1) % _p;
  final h = (u2 - u1) % _p;
  final r = (s2 - s1) % _p;

  if (h == BigInt.zero) {
    if (r == BigInt.zero) return _jacobianDouble(p1);
    return _infinity;
  }

  final hh = (h * h) % _p;
  final hhh = (h * hh) % _p;
  final v = (u1 * hh) % _p;
  final x3 = (r * r - hhh - _two * v) % _p;
  final y3 = (r * (v - x3) - s1 * hhh) % _p;
  final z3 = (p1.z * p2.z * h) % _p;

  return (x: x3, y: y3, z: z3);
}

// ---------------------------------------------------------------------------
// BigInt <-> fixed-width big-endian byte conversions
// ---------------------------------------------------------------------------

BigInt _bytesToBigInt(Uint8List bytes) {
  var result = BigInt.zero;
  for (final byte in bytes) {
    result = (result << 8) | BigInt.from(byte);
  }
  return result;
}

Uint8List _bigIntTo32Bytes(BigInt value) {
  final out = Uint8List(32);
  _writeBigInt32(value, out, 0);
  return out;
}

void _writeBigInt32(BigInt value, Uint8List target, int offset) {
  var v = value;
  for (var i = 31; i >= 0; i--) {
    target[offset + i] = (v & _byteMask).toInt();
    v = v >> 8;
  }
}

final BigInt _byteMask = BigInt.from(0xff);

// ---------------------------------------------------------------------------
// Pure-Dart SHA-256 and HMAC-SHA256 (FIPS 180-4 & RFC 2104)
// ---------------------------------------------------------------------------

final ({Uint32List iv, Uint32List k}) _sha256Constants = _initSha256Constants();

({Uint32List iv, Uint32List k}) _initSha256Constants() {
  const scale = 4294967296.0; // 2^32
  final primes = <int>[];
  var candidate = 2;
  while (primes.length < 64) {
    var isPrime = true;
    for (var d = 2; d * d <= candidate; d++) {
      if (candidate % d == 0) {
        isPrime = false;
        break;
      }
    }
    if (isPrime) primes.add(candidate);
    candidate++;
  }

  final iv = Uint32List(8);
  for (var i = 0; i < 8; i++) {
    final root = math.sqrt(primes[i]);
    iv[i] = ((root - root.floor()) * scale).floor();
  }

  final k = Uint32List(64);
  for (var i = 0; i < 64; i++) {
    final root = math.pow(primes[i], 1.0 / 3.0).toDouble();
    k[i] = ((root - root.floor()) * scale).floor();
  }

  return (iv: iv, k: k);
}

int _rotr32(int value, int bits) =>
    ((value >>> bits) | (value << (32 - bits))) & 0xffffffff;

Uint8List _sha256(Uint8List data) {
  final constants = _sha256Constants;
  final iv = constants.iv;
  final k = constants.k;

  final len = data.length;
  final paddedLen = ((len + 9 + 63) ~/ 64) * 64;
  final padded = Uint8List(paddedLen)
    ..setRange(0, len, data)
    ..[len] = 0x80;

  final bitLen = len * 8;
  final highBits = bitLen ~/ 0x100000000;
  final lowBits = bitLen & 0xffffffff;
  final bd = ByteData.sublistView(padded)
    ..setUint32(paddedLen - 8, highBits)
    ..setUint32(paddedLen - 4, lowBits);

  var h0 = iv[0];
  var h1 = iv[1];
  var h2 = iv[2];
  var h3 = iv[3];
  var h4 = iv[4];
  var h5 = iv[5];
  var h6 = iv[6];
  var h7 = iv[7];

  final w = Uint32List(64);

  for (var offset = 0; offset < paddedLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = bd.getUint32(offset + i * 4);
    }
    for (var i = 16; i < 64; i++) {
      final w15 = w[i - 15];
      final w2 = w[i - 2];
      final s0 = _rotr32(w15, 7) ^ _rotr32(w15, 18) ^ (w15 >>> 3);
      final s1 = _rotr32(w2, 17) ^ _rotr32(w2, 19) ^ (w2 >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    var f = h5;
    var g = h6;
    var h = h7;

    for (var i = 0; i < 64; i++) {
      final s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }

  final out = Uint8List(32);
  ByteData.sublistView(out)
    ..setUint32(0, h0)
    ..setUint32(4, h1)
    ..setUint32(8, h2)
    ..setUint32(12, h3)
    ..setUint32(16, h4)
    ..setUint32(20, h5)
    ..setUint32(24, h6)
    ..setUint32(28, h7);
  return out;
}

Uint8List _hmacSha256(Uint8List key, Uint8List data) {
  final effectiveKey = key.length > 64 ? _sha256(key) : key;
  final inner = Uint8List(64 + data.length);
  final outer = Uint8List(64 + 32);

  for (var i = 0; i < 64; i++) {
    final kb = i < effectiveKey.length ? effectiveKey[i] : 0;
    inner[i] = kb ^ 0x36;
    outer[i] = kb ^ 0x5c;
  }
  inner.setRange(64, inner.length, data);

  final innerHash = _sha256(inner);
  outer.setRange(64, 96, innerHash);
  return _sha256(outer);
}
