import 'dart:convert';
import 'dart:typed_data';

import '../types/address.dart';
import '../types/hex.dart';
import '../types/typed_data.dart';
import 'abi_type.dart';
import 'keccak.dart';

final BigInt _mask32 = BigInt.from(0xFFFFFFFF);
final BigInt _two256 = BigInt.one << 256;

/// Computes the EIP-191 personal message hash of UTF-8 text.
///
/// Format: keccak256("\x19Ethereum Signed Message:\n" + len(message) + message)
/// where `len` counts UTF-8 bytes.
///
/// This is the standard format used by `personal_sign` in wallets. For a
/// byte message (viem `hashMessage({ raw })`) use [hashMessageBytes].
///
/// Example:
/// ```dart
/// final hash = hashMessage('Hello, World!');
/// // Returns the keccak256 hash of the prefixed message
/// ```
String hashMessage(String message) => hashMessageBytes(utf8.encode(message));

/// Computes the EIP-191 personal message hash of raw bytes (viem
/// `hashMessage({ raw })`).
///
/// The length in the prefix is the byte count of [message], so signing a
/// 32-byte hash this way prefixes `32`, not the length of its hex string.
///
/// Example:
/// ```dart
/// final hash = hashMessageBytes(Hex.decode(userOpHash));
/// ```
String hashMessageBytes(List<int> message) {
  final prefix = utf8.encode('\x19Ethereum Signed Message:\n${message.length}');
  final buffer = Uint8List(prefix.length + message.length)
    ..setRange(0, prefix.length, prefix)
    ..setRange(prefix.length, prefix.length + message.length, message);
  return Hex.fromBytes(fastKeccak256(buffer));
}

/// Computes the EIP-712 typed data hash.
///
/// Format: keccak256("\x19\x01" ++ domainSeparator ++ hashStruct(message))
///
/// Example:
/// ```dart
/// final typedData = TypedData(
///   domain: TypedDataDomain(name: 'My App', version: '1', chainId: BigInt.one),
///   types: {'Message': [TypedDataField(name: 'content', type: 'string')]},
///   primaryType: 'Message',
///   message: {'content': 'Hello'},
/// );
/// final hash = hashTypedData(typedData);
/// ```
String hashTypedData(TypedData typedData) {
  final domainSeparator = _computeDomainSeparatorBytes(typedData.domain);
  final structHash = _hashStructBytes(
    typedData.primaryType,
    typedData.message,
    typedData.types,
  );

  final preImage = Uint8List(66)
    ..[0] = 0x19
    ..[1] = 0x01
    ..setRange(2, 34, domainSeparator)
    ..setRange(34, 66, structHash);

  return Hex.fromBytes(fastKeccak256(preImage));
}

/// Computes the EIP-712 domain separator.
///
/// The domain separator is computed by hashing the EIP712Domain struct
/// with only the fields that are present in the domain.
String computeDomainSeparator(TypedDataDomain domain) =>
    Hex.fromBytes(_computeDomainSeparatorBytes(domain));

Uint8List _computeDomainSeparatorBytes(TypedDataDomain domain) {
  final values = <String, Object?>{
    'name': domain.name,
    'version': domain.version,
    'chainId': domain.chainId,
    'verifyingContract': domain.verifyingContract,
    'salt': domain.salt,
  }..removeWhere((_, value) => value == null);
  final fields = [
    for (final field in _domainFields)
      if (values.containsKey(field.name)) field,
  ];
  return _hashStructBytes('EIP712Domain', values, {'EIP712Domain': fields});
}

const _domainFields = [
  TypedDataField(name: 'name', type: 'string'),
  TypedDataField(name: 'version', type: 'string'),
  TypedDataField(name: 'chainId', type: 'uint256'),
  TypedDataField(name: 'verifyingContract', type: 'address'),
  TypedDataField(name: 'salt', type: 'bytes32'),
];

/// Computes the struct hash for EIP-712.
///
/// hashStruct(s) = keccak256(typeHash || encodeData(s))
String hashStruct(
  String primaryType,
  Map<String, dynamic> data,
  Map<String, List<TypedDataField>> types,
) =>
    Hex.fromBytes(_hashStructBytes(primaryType, data, types));

Uint8List _hashStructBytes(
  String primaryType,
  Map<String, dynamic> data,
  Map<String, List<TypedDataField>> types,
) {
  final fields = types[primaryType];
  if (fields == null) {
    throw ArgumentError('Type $primaryType not found in types');
  }

  final typeHash = fastKeccak256Utf8(_encodeType(primaryType, types));
  final buffer = Uint8List((1 + fields.length) * 32)..setRange(0, 32, typeHash);

  for (var i = 0; i < fields.length; i++) {
    final field = fields[i];
    _encodeValueInto(
      field.type,
      data[field.name],
      types,
      buffer,
      (i + 1) * 32,
    );
  }

  return fastKeccak256(buffer);
}

/// Encodes the type string for a struct, including referenced types.
///
/// The format is: PrimaryType(field1 type1,field2 type2,...) ++ ReferencedType1(...) ++ ...
/// Referenced types are sorted alphabetically.
String _encodeType(
  String primaryType,
  Map<String, List<TypedDataField>> types,
) {
  final fields = types[primaryType];
  if (fields == null) {
    throw ArgumentError('Type $primaryType not found in types');
  }

  final referencedTypes = <String>{};
  _findReferencedTypes(primaryType, types, referencedTypes);
  referencedTypes.remove(primaryType);

  final buffer = StringBuffer()..write(_formatTypeString(primaryType, fields));

  final sortedRefs = referencedTypes.toList()..sort();
  for (final refType in sortedRefs) {
    buffer.write(_formatTypeString(refType, types[refType]!));
  }

  return buffer.toString();
}

String _formatTypeString(String typeName, List<TypedDataField> fields) {
  final fieldStrings = fields.map((f) => '${f.type} ${f.name}').join(',');
  return '$typeName($fieldStrings)';
}

void _findReferencedTypes(
  String typeName,
  Map<String, List<TypedDataField>> types,
  Set<String> found,
) {
  if (found.contains(typeName)) return;

  final fields = types[typeName];
  if (fields == null) return;

  found.add(typeName);

  for (final field in fields) {
    final baseType = _getBaseType(field.type);
    if (types.containsKey(baseType)) {
      _findReferencedTypes(baseType, types, found);
    }
  }
}

String _getBaseType(String type) {
  if (type.endsWith('[]')) {
    return type.substring(0, type.length - 2);
  }
  return type;
}

void _encodeValueInto(
  String type,
  dynamic value,
  Map<String, List<TypedDataField>> types,
  Uint8List out,
  int offset,
) {
  if (type.endsWith('[]')) {
    final baseType = type.substring(0, type.length - 2);
    final array = value as List<dynamic>;
    final elemBuffer = Uint8List(array.length * 32);
    for (var i = 0; i < array.length; i++) {
      _encodeValueInto(baseType, array[i], types, elemBuffer, i * 32);
    }
    out.setRange(offset, offset + 32, fastKeccak256(elemBuffer));
    return;
  }

  if (types.containsKey(type)) {
    out.setRange(
      offset,
      offset + 32,
      _hashStructBytes(type, value as Map<String, dynamic>, types),
    );
    return;
  }

  _encodePrimitiveInto(type, value, out, offset);
}

/// Encodes a non-struct, non-array value into a 32-byte word at `out[offset]`.
///
/// `bytes` and `string` are hashed; every atomic type is encoded as a 32-byte
/// ABI word, range-checking integers and sign-extending negative `intN`.
/// `bytesN` string values shorter than N bytes are right-padded with zeros
/// (kept from earlier releases; viem rejects them).
void _encodePrimitiveInto(
  String type,
  dynamic value,
  Uint8List out,
  int offset,
) {
  if (type == 'bytes') {
    final bytes = value is Uint8List ? value : Hex.decode(value as String);
    out.setRange(offset, offset + 32, fastKeccak256(bytes));
    return;
  }
  if (type == 'string') {
    out.setRange(offset, offset + 32, fastKeccak256Utf8(value as String));
    return;
  }

  // Checked here: EIP-712 has no tuple or fixed-size array field types.
  final match = atomicAbiType.firstMatch(type);
  if (match == null) {
    throw ArgumentError('Unsupported type: $type');
  }

  if (type == 'address') {
    final addr = value is EthereumAddress
        ? value
        : EthereumAddress.fromHex(value.toString());
    out.setRange(offset + 12, offset + 32, addr.value);
    return;
  }

  if (type == 'bool') {
    if (value as bool) {
      out[offset + 31] = 1;
    }
    return;
  }

  final bytesSize = match.group(2);
  if (bytesSize != null) {
    final n = int.parse(bytesSize);
    final Uint8List bytes;
    if (value is String) {
      final clean = Hex.strip0x(value);
      if (clean.length > n * 2) {
        throw ArgumentError(
          'Invalid bytes$n length: expected $n, got ${(clean.length + 1) ~/ 2}',
        );
      }
      bytes = clean.length.isOdd
          ? Hex.decode(Hex.padRight(value, n))
          : Hex.decode(value);
    } else if (value is Uint8List) {
      if (value.length != n) {
        throw ArgumentError(
          'Invalid bytes$n length: expected $n, got ${value.length}',
        );
      }
      bytes = value;
    } else if (value is List<int>) {
      if (value.length != n) {
        throw ArgumentError(
          'Invalid bytes$n length: expected $n, got ${value.length}',
        );
      }
      bytes = Uint8List.fromList(value);
    } else {
      bytes = Hex.decode(value.toString());
      if (bytes.length != n) {
        throw ArgumentError(
          'Invalid bytes$n length: expected $n, got ${bytes.length}',
        );
      }
    }
    out.setRange(offset, offset + bytes.length, bytes);
    return;
  }

  // uint* / int*
  final number = switch (value) {
    final BigInt v => v,
    final int v => BigInt.from(v),
    _ => BigInt.parse(value.toString()),
  };
  final signed = type.startsWith('int');
  final widthText = match.group(3);
  final bits = widthText == null ? 256 : int.parse(widthText);
  final min = signed ? -(BigInt.one << (bits - 1)) : BigInt.zero;
  final maxExclusive = BigInt.one << (signed ? bits - 1 : bits);
  if (number < min || number >= maxExclusive) {
    throw ArgumentError.value(number, type, 'out of range for $type');
  }

  if (number == BigInt.zero) return;
  final unsigned = number.isNegative ? _two256 + number : number;
  _writeUint256BigEndian(out, offset, unsigned);
}

void _writeUint256BigEndian(Uint8List out, int offset, BigInt value) {
  var v = value;
  var pos = offset + 32;
  while (v > BigInt.zero) {
    pos -= 4;
    final chunk = (v & _mask32).toInt();
    out[pos] = (chunk >>> 24) & 0xff;
    out[pos + 1] = (chunk >>> 16) & 0xff;
    out[pos + 2] = (chunk >>> 8) & 0xff;
    out[pos + 3] = chunk & 0xff;
    v >>= 32;
  }
}
