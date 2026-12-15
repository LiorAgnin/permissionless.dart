import 'dart:convert';
import 'dart:typed_data';

const int _rateBytes = 136;
const int _rateLanes = 17;

int _u64(int hi, int lo) => (hi << 32) | lo;

final Int64List _roundConstants = Int64List.fromList([
  _u64(0x00000000, 0x00000001),
  _u64(0x00000000, 0x00008082),
  _u64(0x80000000, 0x0000808a),
  _u64(0x80000000, 0x80008000),
  _u64(0x00000000, 0x0000808b),
  _u64(0x00000000, 0x80000001),
  _u64(0x80000000, 0x80008081),
  _u64(0x80000000, 0x00008009),
  _u64(0x00000000, 0x0000008a),
  _u64(0x00000000, 0x00000088),
  _u64(0x00000000, 0x80008009),
  _u64(0x00000000, 0x8000000a),
  _u64(0x00000000, 0x8000808b),
  _u64(0x80000000, 0x0000008b),
  _u64(0x80000000, 0x00008089),
  _u64(0x80000000, 0x00008003),
  _u64(0x80000000, 0x00008002),
  _u64(0x80000000, 0x00000080),
  _u64(0x00000000, 0x0000800a),
  _u64(0x80000000, 0x8000000a),
  _u64(0x80000000, 0x80008081),
  _u64(0x80000000, 0x00008080),
  _u64(0x00000000, 0x80000001),
  _u64(0x80000000, 0x80008008),
]);

// Reusable scratch buffers (safe: synchronous, single-threaded isolate).
final Int64List _state = Int64List(25);
final Uint8List _tail = Uint8List(_rateBytes);
final ByteData _tailData = ByteData.sublistView(_tail);

/// Computes the Ethereum Keccak-256 hash of [input] using native 64-bit lanes.
Uint8List fastKeccak256(Uint8List input) {
  final state = _state..fillRange(0, 25, 0);
  final length = input.length;
  var offset = 0;

  if (length >= _rateBytes) {
    final view = ByteData.sublistView(input);
    while (offset + _rateBytes <= length) {
      for (var i = 0; i < _rateLanes; i++) {
        state[i] ^= view.getInt64(offset + (i << 3), Endian.little);
      }
      _keccakF1600(state);
      offset += _rateBytes;
    }
  }

  final remaining = length - offset;
  if (remaining > 0) {
    _tail.setRange(0, remaining, input, offset);
  }
  _tail.fillRange(remaining, _rateBytes, 0);
  _tail[remaining] ^= 0x01;
  _tail[_rateBytes - 1] ^= 0x80;

  for (var i = 0; i < _rateLanes; i++) {
    state[i] ^= _tailData.getInt64(i << 3, Endian.little);
  }
  _keccakF1600(state);

  final out = Uint8List(32);
  ByteData.sublistView(out)
    ..setInt64(0, state[0], Endian.little)
    ..setInt64(8, state[1], Endian.little)
    ..setInt64(16, state[2], Endian.little)
    ..setInt64(24, state[3], Endian.little);
  return out;
}

/// Computes the Ethereum Keccak-256 hash of the UTF-8 encoding of [input].
Uint8List fastKeccak256Utf8(String input) => fastKeccak256(utf8.encode(input));

void _keccakF1600(Int64List s) {
  var s0 = s[0];
  var s1 = s[1];
  var s2 = s[2];
  var s3 = s[3];
  var s4 = s[4];
  var s5 = s[5];
  var s6 = s[6];
  var s7 = s[7];
  var s8 = s[8];
  var s9 = s[9];
  var s10 = s[10];
  var s11 = s[11];
  var s12 = s[12];
  var s13 = s[13];
  var s14 = s[14];
  var s15 = s[15];
  var s16 = s[16];
  var s17 = s[17];
  var s18 = s[18];
  var s19 = s[19];
  var s20 = s[20];
  var s21 = s[21];
  var s22 = s[22];
  var s23 = s[23];
  var s24 = s[24];

  final rc = _roundConstants;

  for (var round = 0; round < 24; round++) {
    // Theta
    final c0 = s0 ^ s5 ^ s10 ^ s15 ^ s20;
    final c1 = s1 ^ s6 ^ s11 ^ s16 ^ s21;
    final c2 = s2 ^ s7 ^ s12 ^ s17 ^ s22;
    final c3 = s3 ^ s8 ^ s13 ^ s18 ^ s23;
    final c4 = s4 ^ s9 ^ s14 ^ s19 ^ s24;

    final d0 = c4 ^ ((c1 << 1) | (c1 >>> 63));
    final d1 = c0 ^ ((c2 << 1) | (c2 >>> 63));
    final d2 = c1 ^ ((c3 << 1) | (c3 >>> 63));
    final d3 = c2 ^ ((c4 << 1) | (c4 >>> 63));
    final d4 = c3 ^ ((c0 << 1) | (c0 >>> 63));

    // Rho and Pi
    final b0 = s0 ^ d0;
    var t = s1 ^ d1;
    final b10 = (t << 1) | (t >>> 63);
    t = s2 ^ d2;
    final b20 = (t << 62) | (t >>> 2);
    t = s3 ^ d3;
    final b5 = (t << 28) | (t >>> 36);
    t = s4 ^ d4;
    final b15 = (t << 27) | (t >>> 37);

    t = s5 ^ d0;
    final b16 = (t << 36) | (t >>> 28);
    t = s6 ^ d1;
    final b1 = (t << 44) | (t >>> 20);
    t = s7 ^ d2;
    final b11 = (t << 6) | (t >>> 58);
    t = s8 ^ d3;
    final b21 = (t << 55) | (t >>> 9);
    t = s9 ^ d4;
    final b6 = (t << 20) | (t >>> 44);

    t = s10 ^ d0;
    final b7 = (t << 3) | (t >>> 61);
    t = s11 ^ d1;
    final b17 = (t << 10) | (t >>> 54);
    t = s12 ^ d2;
    final b2 = (t << 43) | (t >>> 21);
    t = s13 ^ d3;
    final b12 = (t << 25) | (t >>> 39);
    t = s14 ^ d4;
    final b22 = (t << 39) | (t >>> 25);

    t = s15 ^ d0;
    final b23 = (t << 41) | (t >>> 23);
    t = s16 ^ d1;
    final b8 = (t << 45) | (t >>> 19);
    t = s17 ^ d2;
    final b18 = (t << 15) | (t >>> 49);
    t = s18 ^ d3;
    final b3 = (t << 21) | (t >>> 43);
    t = s19 ^ d4;
    final b13 = (t << 8) | (t >>> 56);

    t = s20 ^ d0;
    final b14 = (t << 18) | (t >>> 46);
    t = s21 ^ d1;
    final b24 = (t << 2) | (t >>> 62);
    t = s22 ^ d2;
    final b9 = (t << 61) | (t >>> 3);
    t = s23 ^ d3;
    final b19 = (t << 56) | (t >>> 8);
    t = s24 ^ d4;
    final b4 = (t << 14) | (t >>> 50);

    // Chi and Iota
    s0 = b0 ^ (~b1 & b2) ^ rc[round];
    s1 = b1 ^ (~b2 & b3);
    s2 = b2 ^ (~b3 & b4);
    s3 = b3 ^ (~b4 & b0);
    s4 = b4 ^ (~b0 & b1);

    s5 = b5 ^ (~b6 & b7);
    s6 = b6 ^ (~b7 & b8);
    s7 = b7 ^ (~b8 & b9);
    s8 = b8 ^ (~b9 & b5);
    s9 = b9 ^ (~b5 & b6);

    s10 = b10 ^ (~b11 & b12);
    s11 = b11 ^ (~b12 & b13);
    s12 = b12 ^ (~b13 & b14);
    s13 = b13 ^ (~b14 & b10);
    s14 = b14 ^ (~b10 & b11);

    s15 = b15 ^ (~b16 & b17);
    s16 = b16 ^ (~b17 & b18);
    s17 = b17 ^ (~b18 & b19);
    s18 = b18 ^ (~b19 & b15);
    s19 = b19 ^ (~b15 & b16);

    s20 = b20 ^ (~b21 & b22);
    s21 = b21 ^ (~b22 & b23);
    s22 = b22 ^ (~b23 & b24);
    s23 = b23 ^ (~b24 & b20);
    s24 = b24 ^ (~b20 & b21);
  }

  s[0] = s0;
  s[1] = s1;
  s[2] = s2;
  s[3] = s3;
  s[4] = s4;
  s[5] = s5;
  s[6] = s6;
  s[7] = s7;
  s[8] = s8;
  s[9] = s9;
  s[10] = s10;
  s[11] = s11;
  s[12] = s12;
  s[13] = s13;
  s[14] = s14;
  s[15] = s15;
  s[16] = s16;
  s[17] = s17;
  s[18] = s18;
  s[19] = s19;
  s[20] = s20;
  s[21] = s21;
  s[22] = s22;
  s[23] = s23;
  s[24] = s24;
}
