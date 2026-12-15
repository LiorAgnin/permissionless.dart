import 'dart:typed_data';
import 'package:convert/convert.dart';

/// Utility class for handling hexadecimal strings in Ethereum.
///
/// All hex strings are expected to have '0x' prefix.
class Hex {
  Hex._();

  /// Same as [fromBytes].
  @Deprecated('Use Hex.fromBytes instead')
  static String encode(List<int> bytes) => fromBytes(bytes);

  /// Converts bytes to a hex string with '0x' prefix.
  static String fromBytes(List<int> bytes) => '0x${hex.encode(bytes)}';

  /// Converts a hex string (with or without '0x' prefix) to bytes.
  static Uint8List decode(String hexString) {
    final cleanHex = strip0x(hexString);
    final paddedHex = cleanHex.length.isOdd ? '0$cleanHex' : cleanHex;
    return Uint8List.fromList(hex.decode(paddedHex));
  }

  /// Removes '0x' prefix if present.
  static String strip0x(String hexString) {
    if (hexString.startsWith('0x') || hexString.startsWith('0X')) {
      return hexString.substring(2);
    }
    return hexString;
  }

  /// Ensures hex string has '0x' prefix.
  static String add0x(String hexString) {
    if (hexString.startsWith('0x') || hexString.startsWith('0X')) {
      return hexString;
    }
    return '0x$hexString';
  }

  /// Pads a hex string to a specific byte length (left-padded with zeros).
  static String padLeft(String hexString, int byteLength) {
    final clean = strip0x(hexString);
    final targetLength = byteLength * 2;
    if (clean.length >= targetLength) {
      return '0x$clean';
    }
    return '0x${clean.padLeft(targetLength, '0')}';
  }

  /// Pads a hex string to a specific byte length (right-padded with zeros).
  static String padRight(String hexString, int byteLength) {
    final clean = strip0x(hexString);
    final targetLength = byteLength * 2;
    if (clean.length >= targetLength) {
      return '0x$clean';
    }
    return '0x${clean.padRight(targetLength, '0')}';
  }

  /// Concatenates multiple hex strings.
  static String concat(List<String> hexStrings) {
    if (hexStrings.isEmpty) return '0x';
    final buffer = StringBuffer('0x');
    for (final s in hexStrings) {
      buffer.write(strip0x(s));
    }
    return buffer.toString();
  }

  /// Gets the byte length of a hex string.
  static int byteLength(String hexString) => strip0x(hexString).length ~/ 2;

  /// Slices a hex string from start to end byte indices.
  static String slice(String hexString, int start, [int? end]) {
    final clean = strip0x(hexString);
    final startChar = start * 2;
    final endChar = end != null ? end * 2 : clean.length;
    return '0x${clean.substring(startChar, endChar)}';
  }

  /// Converts a BigInt to a hex string with '0x' prefix.
  ///
  /// With [byteLength], the result is exactly that many bytes, and a value
  /// outside `0 <= value < 2^(8 * byteLength)` throws an [ArgumentError]
  /// naming [name]. Padding alone would emit a wider word that shifts every
  /// field packed after it.
  static String fromBigInt(BigInt value, {int? byteLength, String? name}) {
    var hexStr = value.toRadixString(16);
    if (byteLength != null) {
      if (value.isNegative || value.bitLength > byteLength * 8) {
        throw ArgumentError.value(
          value,
          name ?? 'value',
          'must fit in uint${byteLength * 8} (0 <= value < 2^${byteLength * 8})',
        );
      }
      hexStr = hexStr.padLeft(byteLength * 2, '0');
    }
    return '0x$hexStr';
  }

  /// Converts a hex string to BigInt.
  static BigInt toBigInt(String hexString) {
    final clean = strip0x(hexString);
    if (clean.isEmpty) return BigInt.zero;
    return BigInt.parse(clean, radix: 16);
  }

  static final RegExp _hexPattern = RegExp(r'^[0-9a-fA-F]+$');

  /// Checks if a string is a valid hex string.
  static bool isValid(String hexString) {
    final clean = strip0x(hexString);
    if (clean.isEmpty) return true;
    return _hexPattern.hasMatch(clean);
  }

  /// Empty hex value.
  static const String empty = '0x';

  /// 32 zero bytes (256 bits) as a hex string.
  static const String zero32 =
      '0x0000000000000000000000000000000000000000000000000000000000000000';

  /// 20 zero bytes (160 bits) as a hex string, representing a null address.
  static const String zero20 = '0x0000000000000000000000000000000000000000';
}
