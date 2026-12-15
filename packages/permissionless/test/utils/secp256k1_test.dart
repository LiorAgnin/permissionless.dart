import 'dart:math';
import 'dart:typed_data';

import 'package:permissionless/src/types/hex.dart';
import 'package:permissionless/src/utils/secp256k1.dart';
import 'package:test/test.dart';
import 'package:web3dart/web3dart.dart' as web3;

final BigInt _secp256k1N = BigInt.parse(
  'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
  radix: 16,
);

final BigInt _halfN = _secp256k1N >> 1;

Uint8List _randomBytes(Random rng, int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rng.nextInt(256);
  }
  return out;
}

Uint8List _bigIntTo32Bytes(BigInt value) {
  final hex = value.toRadixString(16).padLeft(64, '0');
  return Hex.decode(hex);
}

BigInt _bytesToBigInt(Uint8List bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b);
  }
  return result;
}

void main() {
  // Known Anvil / Foundry default test private keys.
  const knownKeys = [
    '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80',
    '0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d',
    '0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a',
    '0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318',
    '0x4c335d435862cef4957f979164fd97950e198ea9156c68f84fa02700fdb68245',
  ];

  group('secp256k1PublicKey', () {
    test('matches web3dart.privateKeyBytesToPublic for known keys', () {
      for (final keyHex in knownKeys) {
        final keyBytes = Hex.decode(keyHex);
        final keyInt = parseSecp256k1PrivateKey(keyHex);

        final actual = secp256k1PublicKey(keyInt);
        final expected = web3.privateKeyBytesToPublic(keyBytes);

        expect(actual.length, 64);
        expect(actual, orderedEquals(expected));
      }
    });

    test('matches web3dart for 60 pseudorandom private keys', () {
      final rng = Random(20260401);
      for (var i = 0; i < 60; i++) {
        final keyBytes = _randomBytes(rng, 32);
        var keyInt = _bytesToBigInt(keyBytes);
        if (keyInt == BigInt.zero || keyInt >= _secp256k1N) {
          keyInt = (keyInt % (_secp256k1N - BigInt.one)) + BigInt.one;
        }

        final actual = secp256k1PublicKey(keyInt);
        final expected = web3.privateKeyBytesToPublic(_bigIntTo32Bytes(keyInt));

        expect(actual, orderedEquals(expected));
      }
    });

    test('matches web3dart for boundary and leading-zero private keys', () {
      final boundaryKeys = [
        BigInt.one,
        BigInt.two,
        BigInt.from(0xdeadbeef),
        BigInt.one << 128,
        BigInt.one << 255,
        _secp256k1N - BigInt.two,
        _secp256k1N - BigInt.one,
      ];

      for (final keyInt in boundaryKeys) {
        final actual = secp256k1PublicKey(keyInt);
        final expected = web3.privateKeyBytesToPublic(_bigIntTo32Bytes(keyInt));
        expect(actual, orderedEquals(expected));
      }
    });
  });

  group('secp256k1Sign', () {
    test('matches web3dart.sign byte-for-byte across 64 pseudorandom pairs',
        () {
      final rng = Random(424242);
      var sawV27 = false;
      var sawV28 = false;

      for (var i = 0; i < 64; i++) {
        final keyBytes = _randomBytes(rng, 32);
        var keyInt = _bytesToBigInt(keyBytes);
        if (keyInt == BigInt.zero || keyInt >= _secp256k1N) {
          keyInt = (keyInt % (_secp256k1N - BigInt.one)) + BigInt.one;
        }
        final canonicalKeyBytes = _bigIntTo32Bytes(keyInt);
        final digest = _randomBytes(rng, 32);

        final actual = secp256k1Sign(digest, keyInt);
        final expected = web3.sign(digest, canonicalKeyBytes);

        expect(actual.r, equals(expected.r), reason: 'r mismatch at #$i');
        expect(actual.s, equals(expected.s), reason: 's mismatch at #$i');
        expect(actual.v, equals(expected.v), reason: 'v mismatch at #$i');
        expect(actual.s <= _halfN, isTrue, reason: 'EIP-2 low-s violated');

        if (actual.v == 27) sawV27 = true;
        if (actual.v == 28) sawV28 = true;
      }

      expect(sawV27, isTrue, reason: 'expected to observe v == 27');
      expect(sawV28, isTrue, reason: 'expected to observe v == 28');
    });

    test('matches web3dart.sign for known Anvil/Foundry keys', () {
      final digests = [
        Hex.decode(
          '0x8f2a55949038a9610f50fb23b5883af3b4ecb3c3bb792cbcefbd1542c692be63',
        ),
        Hex.decode(
          '0xdeadbeefcafebabe0123456789abcdefdeadbeefcafebabe0123456789abcdef',
        ),
      ];

      for (final keyHex in knownKeys) {
        final keyBytes = Hex.decode(keyHex);
        final keyInt = parseSecp256k1PrivateKey(keyHex);

        for (final digest in digests) {
          final actual = secp256k1Sign(digest, keyInt);
          final expected = web3.sign(digest, keyBytes);

          expect(actual.r, equals(expected.r));
          expect(actual.s, equals(expected.s));
          expect(actual.v, equals(expected.v));
        }
      }
    });

    test('ecRecover recovers the exact public key for generated signatures',
        () {
      final rng = Random(1337);
      for (var i = 0; i < 32; i++) {
        final keyInt = (_bytesToBigInt(_randomBytes(rng, 32)) %
                (_secp256k1N - BigInt.one)) +
            BigInt.one;
        final digest = _randomBytes(rng, 32);

        final sig = secp256k1Sign(digest, keyInt);
        final expectedPub = secp256k1PublicKey(keyInt);
        final recovered = web3.ecRecover(
          digest,
          web3.MsgSignature(sig.r, sig.s, sig.v),
        );

        // web3.ecRecover returns minimal big-endian bytes without leading 0x00.
        expect(
          _bytesToBigInt(recovered),
          equals(_bytesToBigInt(expectedPub)),
        );
      }
    });

    test('handles leading-zero private keys and leading-zero digests', () {
      final leadingZeroKeys = [
        BigInt.one,
        BigInt.from(0x0000000000000042),
        BigInt.parse(
          '0000000000000000000000000000000000000000000000000000000000ff00ff',
          radix: 16,
        ),
      ];
      final leadingZeroDigests = [
        Uint8List(32), // all zeros
        _bigIntTo32Bytes(BigInt.one),
        _bigIntTo32Bytes(BigInt.from(0x1234)),
      ];

      for (final keyInt in leadingZeroKeys) {
        final keyBytes = _bigIntTo32Bytes(keyInt);
        for (final digest in leadingZeroDigests) {
          final actual = secp256k1Sign(digest, keyInt);
          final expected = web3.sign(digest, keyBytes);

          expect(actual.r, equals(expected.r));
          expect(actual.s, equals(expected.s));
          expect(actual.v, equals(expected.v));

          final recovered = web3.ecRecover(
            digest,
            web3.MsgSignature(actual.r, actual.s, actual.v),
          );
          expect(
            _bytesToBigInt(recovered),
            equals(_bytesToBigInt(secp256k1PublicKey(keyInt))),
          );
        }
      }
    });

    test('handles digests greater than or equal to curve order n', () {
      final keyInt = parseSecp256k1PrivateKey(knownKeys.first);
      final keyBytes = Hex.decode(knownKeys.first);

      // Digests strictly greater than n match web3dart byte-for-byte.
      final greaterThanN = [
        _bigIntTo32Bytes(_secp256k1N + BigInt.one),
        Uint8List(32)..fillRange(0, 32, 0xff),
      ];
      for (final digest in greaterThanN) {
        final actual = secp256k1Sign(digest, keyInt);
        final expected = web3.sign(digest, keyBytes);

        expect(actual.r, equals(expected.r));
        expect(actual.s, equals(expected.s));
        expect(actual.v, equals(expected.v));
      }

      // Digest equal to n: RFC 6979 bits2octets reduces z mod n = 0.
      // Verify the signature is canonical low-s and recovers the signer.
      final equalToN = _bigIntTo32Bytes(_secp256k1N);
      final sig = secp256k1Sign(equalToN, keyInt);
      expect(sig.s <= _halfN, isTrue);
      final recovered = web3.ecRecover(
        equalToN,
        web3.MsgSignature(sig.r, sig.s, sig.v),
      );
      expect(
        _bytesToBigInt(recovered),
        equals(_bytesToBigInt(secp256k1PublicKey(keyInt))),
      );
    });
  });

  group('private key validation', () {
    test('parseSecp256k1PrivateKey accepts with or without 0x prefix', () {
      final with0x = parseSecp256k1PrivateKey(knownKeys.first);
      final without0x = parseSecp256k1PrivateKey(knownKeys.first.substring(2));
      expect(with0x, equals(without0x));
    });

    test('rejects zero, negative, and >= n private keys', () {
      final digest = Uint8List(32);
      for (final invalid in [
        BigInt.zero,
        -BigInt.one,
        _secp256k1N,
        _secp256k1N + BigInt.one,
      ]) {
        expect(() => secp256k1PublicKey(invalid), throwsArgumentError);
        expect(() => secp256k1Sign(digest, invalid), throwsArgumentError);
      }

      expect(() => parseSecp256k1PrivateKey('0x00'), throwsArgumentError);
      expect(
        () => parseSecp256k1PrivateKey(
          '0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
        ),
        throwsArgumentError,
      );
    });
  });
}
