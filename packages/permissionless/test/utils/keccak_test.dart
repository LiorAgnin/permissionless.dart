import 'dart:math';
import 'dart:typed_data';

import 'package:permissionless/permissionless.dart';
import 'package:permissionless/src/utils/keccak.dart';
import 'package:test/test.dart';
import 'package:web3dart/web3dart.dart' show keccak256, keccakUtf8;

void main() {
  group('fastKeccak256', () {
    test('matches standard Ethereum vectors', () {
      expect(
        Hex.fromBytes(fastKeccak256(Uint8List(0))),
        equals(
          '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470',
        ),
      );
      expect(
        Hex.fromBytes(fastKeccak256Utf8('')),
        equals(
          '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470',
        ),
      );
      expect(
        Hex.fromBytes(fastKeccak256Utf8('transfer(address,uint256)')),
        equals(
          '0xa9059cbb2ab09eb219583f4a59a5d0623ade346d962bcd4e46b11da047c9049b',
        ),
      );
    });

    for (final length in [0, 1, 32, 64, 135, 136, 137, 272, 1024, 5000]) {
      test('matches web3dart keccak256 for $length bytes', () {
        final rng = Random(length + 0x5f3759df);
        final input = Uint8List.fromList(
          List<int>.generate(length, (_) => rng.nextInt(256)),
        );
        expect(fastKeccak256(input), equals(keccak256(input)));
      });
    }

    test('matches web3dart keccak256 for subviews with non-zero offsetInBytes',
        () {
      final rng = Random(42);
      final backing = Uint8List.fromList(
        List<int>.generate(1024, (_) => rng.nextInt(256)),
      );

      for (final offset in [1, 3, 7, 8, 13, 135, 136, 137]) {
        for (final length in [0, 1, 32, 64, 135, 136, 137, 272, 500]) {
          final view = Uint8List.sublistView(backing, offset, offset + length);
          final copy = Uint8List.fromList(view);
          expect(
            fastKeccak256(view),
            equals(keccak256(copy)),
            reason: 'offset=$offset, length=$length',
          );
        }
      }
    });

    test('fastKeccak256Utf8 matches web3dart keccakUtf8', () {
      for (final text in [
        '',
        'hello',
        'transfer(address,uint256)',
        'Hello 🌍! héllo',
        'a' * 300,
      ]) {
        expect(fastKeccak256Utf8(text), equals(keccakUtf8(text)));
      }
    });

    test('returns independent output buffers across calls', () {
      final first = fastKeccak256Utf8('first');
      final firstSnapshot = Uint8List.fromList(first);
      final second = fastKeccak256Utf8('second');

      expect(first, equals(firstSnapshot));
      expect(first, isNot(equals(second)));
    });
  });
}
