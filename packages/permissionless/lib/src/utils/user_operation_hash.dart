import 'dart:typed_data';

import '../types/address.dart';
import '../types/eip7702.dart';
import '../types/hex.dart';
import '../types/typed_data.dart';
import '../types/user_operation.dart';
import 'keccak.dart';
import 'message_hash.dart';
import 'packed_user_operation.dart';

final BigInt _mask32 = BigInt.from(0xFFFFFFFF);
final Uint8List _emptyBytes = Uint8List(0);
final Uint8List _emptyKeccak = fastKeccak256(_emptyBytes);

/// Computes the hash the EntryPoint assigns to a UserOperation
/// (`EntryPoint.getUserOpHash`), mirroring viem `getUserOperationHash`:
/// - **v0.6** ([UserOperationV06]): `keccak256(abi.encode(keccak256(pack(op)),
///   entryPoint, chainId))` with unpacked uint256 gas fields
/// - **v0.7** ([UserOperationV07]): the same outer hash over the packed layout
/// - **v0.8** ([UserOperationV07]): EIP-712 hash of
///   [getUserOperationTypedData]
///
/// When [userOperation]'s factory is the EIP-7702 marker, pass the delegation
/// (authorization) address as [eip7702DelegationAddress] so `initCode` is
/// `delegation ‖ factoryData`, as the EntryPoint hashes it.
///
/// Throws [ArgumentError] when the operation layout does not match
/// [entryPointVersion].
String getUserOperationHash({
  required UserOperation userOperation,
  required EthereumAddress entryPointAddress,
  required EntryPointVersion entryPointVersion,
  required BigInt chainId,
  EthereumAddress? eip7702DelegationAddress,
}) {
  switch ((entryPointVersion, userOperation)) {
    case (EntryPointVersion.v06, final UserOperationV06 op):
      return _outerHash(_packV06(op), entryPointAddress, chainId);
    case (EntryPointVersion.v07, final UserOperationV07 op):
      return _outerHash(
        _packV07(op, eip7702DelegationAddress),
        entryPointAddress,
        chainId,
      );
    case (EntryPointVersion.v08, final UserOperationV07 op):
      return hashTypedData(
        getUserOperationTypedData(
          userOperation: op,
          entryPointAddress: entryPointAddress,
          chainId: chainId,
          eip7702DelegationAddress: eip7702DelegationAddress,
        ),
      );
    case _:
      throw ArgumentError.value(
        userOperation.runtimeType,
        'userOperation',
        'EntryPoint ${entryPointVersion.value} does not hash this '
            'UserOperation layout',
      );
  }
}

/// The EIP-712 typed data an EntryPoint v0.8 account signs for
/// [userOperation] (viem `getUserOperationTypedData`).
TypedData getUserOperationTypedData({
  required UserOperationV07 userOperation,
  required EthereumAddress entryPointAddress,
  required BigInt chainId,
  EthereumAddress? eip7702DelegationAddress,
}) =>
    TypedData(
      domain: TypedDataDomain(
        name: 'ERC4337',
        version: '1',
        chainId: chainId,
        verifyingContract: entryPointAddress,
      ),
      types: {
        'EIP712Domain': [
          const TypedDataField(name: 'name', type: 'string'),
          const TypedDataField(name: 'version', type: 'string'),
          const TypedDataField(name: 'chainId', type: 'uint256'),
          const TypedDataField(name: 'verifyingContract', type: 'address'),
        ],
        'PackedUserOperation': [
          const TypedDataField(name: 'sender', type: 'address'),
          const TypedDataField(name: 'nonce', type: 'uint256'),
          const TypedDataField(name: 'initCode', type: 'bytes'),
          const TypedDataField(name: 'callData', type: 'bytes'),
          const TypedDataField(name: 'accountGasLimits', type: 'bytes32'),
          const TypedDataField(name: 'preVerificationGas', type: 'uint256'),
          const TypedDataField(name: 'gasFees', type: 'bytes32'),
          const TypedDataField(name: 'paymasterAndData', type: 'bytes'),
        ],
      },
      primaryType: 'PackedUserOperation',
      message: {
        'sender': userOperation.sender.hex,
        'nonce': userOperation.nonce.toString(),
        'initCode': getInitCode(
          userOperation,
          delegationAddress: eip7702DelegationAddress,
        ),
        'callData': userOperation.callData,
        'accountGasLimits': getAccountGasLimits(userOperation),
        'preVerificationGas': userOperation.preVerificationGas.toString(),
        'gasFees': getGasFees(userOperation),
        'paymasterAndData': getPaymasterAndData(userOperation),
      },
    );

Uint8List _decodeOptionalHex(String? data) {
  if (data == null || data == '0x' || data.isEmpty) return _emptyBytes;
  return Hex.decode(data);
}

Uint8List _keccakHexBytes(String data) {
  if (data == '0x' || data.isEmpty) return _emptyKeccak;
  return fastKeccak256(Hex.decode(data));
}

String _outerHash(
  Uint8List packed,
  EthereumAddress entryPoint,
  BigInt chainId,
) {
  final buffer = Uint8List(96)
    ..setRange(0, 32, fastKeccak256(packed))
    ..setRange(44, 64, entryPoint.value);
  _writeUint(buffer, 64, 32, chainId);
  return Hex.fromBytes(fastKeccak256(buffer));
}

Uint8List _packV06(UserOperationV06 op) {
  final buffer = Uint8List(320)..setRange(12, 32, op.sender.value);
  _writeUint(buffer, 32, 32, op.nonce);
  buffer
    ..setRange(64, 96, _keccakHexBytes(op.initCode))
    ..setRange(96, 128, _keccakHexBytes(op.callData));
  _writeUint(buffer, 128, 32, op.callGasLimit);
  _writeUint(buffer, 160, 32, op.verificationGasLimit);
  _writeUint(buffer, 192, 32, op.preVerificationGas);
  _writeUint(buffer, 224, 32, op.maxFeePerGas);
  _writeUint(buffer, 256, 32, op.maxPriorityFeePerGas);
  buffer.setRange(288, 320, _keccakHexBytes(op.paymasterAndData));
  return buffer;
}

Uint8List _packV07(UserOperationV07 op, EthereumAddress? delegation) {
  final buffer = Uint8List(256)..setRange(12, 32, op.sender.value);
  _writeUint(buffer, 32, 32, op.nonce);
  buffer
    ..setRange(64, 96, _initCodeHashV07(op, delegation))
    ..setRange(96, 128, _keccakHexBytes(op.callData));
  _writeUint(
    buffer,
    128,
    16,
    op.verificationGasLimit,
    name: 'verificationGasLimit',
  );
  _writeUint(buffer, 144, 16, op.callGasLimit, name: 'callGasLimit');
  _writeUint(buffer, 160, 32, op.preVerificationGas);
  _writeUint(
    buffer,
    192,
    16,
    op.maxPriorityFeePerGas,
    name: 'maxPriorityFeePerGas',
  );
  _writeUint(buffer, 208, 16, op.maxFeePerGas, name: 'maxFeePerGas');
  buffer.setRange(224, 256, _paymasterAndDataHashV07(op));
  return buffer;
}

Uint8List _initCodeHashV07(
  UserOperationV07 op,
  EthereumAddress? delegation,
) {
  final factory = op.factory;
  if (factory == null) return _emptyKeccak;

  if (isEip7702FactoryMarker(factory)) {
    if (delegation == null) {
      return fastKeccak256(eip7702FactoryMarkerAddress.value);
    }
    final data = _decodeOptionalHex(op.factoryData);
    if (data.isEmpty) return fastKeccak256(delegation.value);
    final buffer = Uint8List(20 + data.length)
      ..setRange(0, 20, delegation.value)
      ..setRange(20, 20 + data.length, data);
    return fastKeccak256(buffer);
  }

  final data = _decodeOptionalHex(op.factoryData);
  if (data.isEmpty) return fastKeccak256(factory.value);
  final buffer = Uint8List(20 + data.length)
    ..setRange(0, 20, factory.value)
    ..setRange(20, 20 + data.length, data);
  return fastKeccak256(buffer);
}

Uint8List _paymasterAndDataHashV07(UserOperationV07 op) {
  final paymaster = op.paymaster;
  if (paymaster == null) return _emptyKeccak;

  final pmData = _decodeOptionalHex(op.paymasterData);
  final buffer = Uint8List(52 + pmData.length)
    ..setRange(0, 20, paymaster.value);
  _writeUint(
    buffer,
    20,
    16,
    op.paymasterVerificationGasLimit ?? BigInt.zero,
    name: 'paymasterVerificationGasLimit',
  );
  _writeUint(
    buffer,
    36,
    16,
    op.paymasterPostOpGasLimit ?? BigInt.zero,
    name: 'paymasterPostOpGasLimit',
  );
  if (pmData.isNotEmpty) {
    buffer.setRange(52, 52 + pmData.length, pmData);
  }
  return fastKeccak256(buffer);
}

void _writeUint(
  Uint8List out,
  int offset,
  int byteLength,
  BigInt value, {
  String? name,
}) {
  if (value.isNegative || value.bitLength > byteLength * 8) {
    throw ArgumentError.value(
      value,
      name ?? 'value',
      'must fit in uint${byteLength * 8} (0 <= value < 2^${byteLength * 8})',
    );
  }
  var v = value;
  var pos = offset + byteLength;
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
