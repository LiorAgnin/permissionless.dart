import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:permissionless/permissionless.dart';
import 'package:permissionless/src/utils/keccak.dart';
import 'package:permissionless/src/utils/secp256k1.dart';
import 'package:test/test.dart';
import 'package:web3dart/web3dart.dart' as web3;

final BigInt _secp256k1P = BigInt.parse(
  'fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f',
  radix: 16,
);

final BigInt _secp256k1N = BigInt.parse(
  'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
  radix: 16,
);

final BigInt _halfN = _secp256k1N >> 1;
final BigInt _two256 = BigInt.one << 256;
final BigInt _two128 = BigInt.one << 128;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

Uint8List _randomBytes(Random rng, int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rng.nextInt(256);
  }
  return out;
}

BigInt _bytesToBigInt(Uint8List bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b);
  }
  return result;
}

Uint8List _bigIntTo32Bytes(BigInt value) =>
    Hex.decode(value.toRadixString(16).padLeft(64, '0'));

BigInt _randomScalar(Random rng) =>
    (_bytesToBigInt(_randomBytes(rng, 32)) % (_secp256k1N - BigInt.one)) +
    BigInt.one;

({BigInt x, BigInt y}) _splitPubKey(Uint8List pubKey64) {
  if (pubKey64.length != 64) {
    throw StateError('Expected 64-byte public key, got ${pubKey64.length}');
  }
  return (
    x: _bytesToBigInt(Uint8List.sublistView(pubKey64, 0, 32)),
    y: _bytesToBigInt(Uint8List.sublistView(pubKey64, 32, 64)),
  );
}

/// Independent affine secp256k1 point addition for algebraic verification.
({BigInt x, BigInt y}) _affineAdd(
  ({BigInt x, BigInt y}) p1,
  ({BigInt x, BigInt y}) p2,
) {
  final BigInt lambda;
  if (p1.x == p2.x) {
    if (p1.y != p2.y) {
      throw StateError('Sum is point at infinity');
    }
    lambda = (BigInt.from(3) *
            p1.x *
            p1.x *
            (BigInt.two * p1.y).modInverse(_secp256k1P)) %
        _secp256k1P;
  } else {
    lambda = ((p2.y - p1.y) *
            ((p2.x - p1.x) % _secp256k1P).modInverse(_secp256k1P)) %
        _secp256k1P;
  }
  final x3 = (lambda * lambda - p1.x - p2.x) % _secp256k1P;
  final y3 = (lambda * (p1.x - x3) - p1.y) % _secp256k1P;
  return (x: x3, y: y3);
}

/// Independent double-and-add affine scalar multiplication for verifying
/// ECDSA verification equation `u1 * G + u2 * Q`.
({BigInt x, BigInt y})? _affineScalarMult(
  ({BigInt x, BigInt y}) point,
  BigInt scalar,
) {
  var k = scalar % _secp256k1N;
  if (k == BigInt.zero) return null;
  ({BigInt x, BigInt y})? acc;
  var addend = point;
  while (k > BigInt.zero) {
    if (k.isOdd) {
      acc = acc == null ? addend : _affineAdd(acc, addend);
    }
    addend = _affineAdd(addend, addend);
    k >>= 1;
  }
  return acc;
}

/// Runs [body] inside a guarded zone and fails if ANY unhandled async error
/// leaks out of concurrent futures.
Future<void> _assertNoUnhandledZoneErrors(
  Future<void> Function() body,
) async {
  final unhandled = <(Object, StackTrace)>[];
  final completer = Completer<void>();

  unawaited(
    runZonedGuarded(
      () async {
        try {
          await body();
          // Flush pending microtasks and timers so delayed unhandled errors fire.
          await Future<void>.delayed(const Duration(milliseconds: 25));
          if (!completer.isCompleted) completer.complete();
        } catch (e, st) {
          if (!completer.isCompleted) completer.completeError(e, st);
        }
      },
      (error, stack) {
        unhandled.add((error, stack));
      },
    ),
  );

  await completer.future;
  expect(
    unhandled,
    isEmpty,
    reason: 'Leaked unhandled async error(s): '
        '${unhandled.map((e) => e.$1).toList()}',
  );
}

// ---------------------------------------------------------------------------
// Independent spec-level EIP-712 reference encoder (uses only web3.keccak256)
// ---------------------------------------------------------------------------

String _specEncodeType(
  String primaryType,
  Map<String, List<TypedDataField>> types,
) {
  final found = <String>{};
  void visit(String name) {
    if (!found.add(name)) return;
    final fields = types[name];
    if (fields == null) return;
    for (final f in fields) {
      final base = f.type.endsWith('[]')
          ? f.type.substring(0, f.type.length - 2)
          : f.type;
      if (types.containsKey(base)) visit(base);
    }
  }

  visit(primaryType);
  found.remove(primaryType);
  final sorted = found.toList()..sort();

  String fmt(String name) {
    final fields = types[name]!;
    return '$name(${fields.map((f) => '${f.type} ${f.name}').join(',')})';
  }

  return [fmt(primaryType), ...sorted.map(fmt)].join();
}

Uint8List _specEncodeValue(
  String type,
  dynamic value,
  Map<String, List<TypedDataField>> types,
) {
  if (type.endsWith('[]')) {
    final base = type.substring(0, type.length - 2);
    final list = value as List<dynamic>;
    final builder = BytesBuilder(copy: false);
    for (final item in list) {
      builder.add(_specEncodeValue(base, item, types));
    }
    return web3.keccak256(builder.takeBytes());
  }
  if (types.containsKey(type)) {
    return _specHashStruct(type, value as Map<String, dynamic>, types);
  }
  if (type == 'string') {
    return web3.keccak256(Uint8List.fromList(utf8.encode(value as String)));
  }
  if (type == 'bytes') {
    final raw = value is Uint8List ? value : Hex.decode(value as String);
    return web3.keccak256(raw);
  }
  if (type == 'address') {
    final addr = value is EthereumAddress
        ? value
        : EthereumAddress.fromHex(value.toString());
    return Uint8List(32)..setRange(12, 32, addr.value);
  }
  if (type == 'bool') {
    final out = Uint8List(32);
    if (value as bool) out[31] = 1;
    return out;
  }
  if (type.startsWith('bytes')) {
    final n = int.parse(type.substring(5));
    final Uint8List raw;
    if (value is String) {
      raw = Hex.decode(Hex.padRight(value, n));
    } else if (value is Uint8List) {
      raw = value;
    } else {
      raw = Uint8List.fromList(value as List<int>);
    }
    return Uint8List(32)..setRange(0, raw.length, raw);
  }
  if (type.startsWith('uint') || type.startsWith('int')) {
    final v = switch (value) {
      final BigInt b => b,
      final int i => BigInt.from(i),
      _ => BigInt.parse(value.toString()),
    };
    final u = v.isNegative ? _two256 + v : v;
    return _bigIntTo32Bytes(u);
  }
  throw ArgumentError('Unsupported spec type: $type');
}

Uint8List _specHashStruct(
  String primaryType,
  Map<String, dynamic> data,
  Map<String, List<TypedDataField>> types,
) {
  final typeHash = web3.keccak256(
    Uint8List.fromList(utf8.encode(_specEncodeType(primaryType, types))),
  );
  final builder = BytesBuilder(copy: false)..add(typeHash);
  for (final field in types[primaryType]!) {
    builder.add(_specEncodeValue(field.type, data[field.name], types));
  }
  return web3.keccak256(builder.takeBytes());
}

String _specHashTypedData(TypedData td) {
  final domainValues = <String, Object?>{
    'name': td.domain.name,
    'version': td.domain.version,
    'chainId': td.domain.chainId,
    'verifyingContract': td.domain.verifyingContract,
    'salt': td.domain.salt,
  }..removeWhere((_, v) => v == null);
  const allDomainFields = [
    TypedDataField(name: 'name', type: 'string'),
    TypedDataField(name: 'version', type: 'string'),
    TypedDataField(name: 'chainId', type: 'uint256'),
    TypedDataField(name: 'verifyingContract', type: 'address'),
    TypedDataField(name: 'salt', type: 'bytes32'),
  ];
  final domainFields = [
    for (final f in allDomainFields)
      if (domainValues.containsKey(f.name)) f,
  ];
  final domainSep = _specHashStruct(
    'EIP712Domain',
    domainValues,
    {'EIP712Domain': domainFields},
  );
  final structHash = _specHashStruct(td.primaryType, td.message, td.types);
  final pre = Uint8List(66)
    ..[0] = 0x19
    ..[1] = 0x01
    ..setRange(2, 34, domainSep)
    ..setRange(34, 66, structHash);
  return Hex.fromBytes(web3.keccak256(pre));
}

// ---------------------------------------------------------------------------
// Test doubles for concurrency / failure-injection tests
// ---------------------------------------------------------------------------

class _FaultyAccountOwner implements AccountOwner {
  _FaultyAccountOwner(
    this._inner, {
    required this.onSign,
    EthereumAddress? addressOverride,
  }) : _addressOverride = addressOverride;

  final AccountOwner _inner;
  final Future<String> Function(String hash, AccountOwner inner) onSign;
  final EthereumAddress? _addressOverride;

  @override
  String get type => _inner.type;

  @override
  EthereumAddress get address => _addressOverride ?? _inner.address;

  @override
  Future<String> signPersonalMessage(String hash) => onSign(hash, _inner);

  @override
  Future<String> signRawHash(String hash) => onSign(hash, _inner);

  @override
  Future<String> signTypedData(TypedData typedData) =>
      onSign(hashTypedData(typedData), _inner);
}

class _SyncThrowingWebAuthnOwner extends WebAuthnAccountOwner {
  const _SyncThrowingWebAuthnOwner(this.x, this.y, this.credentialId);

  @override
  final BigInt x;

  @override
  final BigInt y;

  @override
  final Uint8List credentialId;

  @override
  Future<P256SignatureData> signP256(String hash) {
    // Deliberately non-async synchronous throw to verify _signWithOwners
    // never leaves earlier owner futures unhandled.
    throw UnsupportedError('synchronous WebAuthn failure');
  }
}

class _DelayedWebAuthnOwner extends WebAuthnAccountOwner {
  const _DelayedWebAuthnOwner(
    this.x,
    this.y,
    this.credentialId,
    this._delay,
  );

  @override
  final BigInt x;

  @override
  final BigInt y;

  @override
  final Uint8List credentialId;

  final Duration _delay;

  @override
  Future<P256SignatureData> signP256(String hash) async {
    await Future<void>.delayed(_delay);
    const json =
        '{"type":"webauthn.get","challenge":"abc","origin":"https://example.com"}';
    return P256SignatureData(
      r: BigInt.from(0x11111111),
      s: BigInt.from(0x22222222),
      authenticatorData: Uint8List.fromList(List<int>.filled(37, 0xaa)),
      clientDataJSON: json,
      challengeIndex: json.indexOf('"challenge"'),
      typeIndex: json.indexOf('"type"'),
    );
  }
}

class _SyncThrowingAddressAccount implements SmartAccount {
  _SyncThrowingAddressAccount(this._inner);

  final SmartAccount _inner;

  @override
  BigInt get chainId => _inner.chainId;

  @override
  EthereumAddress get entryPoint => _inner.entryPoint;

  @override
  BigInt get nonceKey => _inner.nonceKey;

  @override
  bool get isWebAuthn => _inner.isWebAuthn;

  @override
  Future<EthereumAddress> getAddress() {
    // Deliberately non-async synchronous throw.
    throw StateError('sync getAddress failure');
  }

  @override
  Future<String> getInitCode() => _inner.getInitCode();

  @override
  Future<({EthereumAddress factory, String factoryData})?> getFactoryData() =>
      _inner.getFactoryData();

  @override
  String encodeCall(Call call) => _inner.encodeCall(call);

  @override
  String encodeCalls(List<Call> calls) => _inner.encodeCalls(calls);

  @override
  List<Call> decodeCalls(String callData) => _inner.decodeCalls(callData);

  @override
  String getStubSignature() => _inner.getStubSignature();

  @override
  Future<String> signUserOperation(UserOperationV07 userOp) =>
      _inner.signUserOperation(userOp);

  @override
  Future<String> sign(String hash) => _inner.sign(hash);

  @override
  Future<String> signMessage(String message) => _inner.signMessage(message);

  @override
  Future<String> signTypedData(TypedData typedData) =>
      _inner.signTypedData(typedData);
}

http.Response _rpcResult(dynamic id, dynamic result) => http.Response(
      jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
      200,
    );

http.Response _rpcError(dynamic id, int code, String message) => http.Response(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      }),
      200,
    );

void main() {
  // =========================================================================
  // 1. secp256k1 algebraic & cryptographic invariants
  // =========================================================================
  group('secp256k1 algebraic & cryptographic invariants', () {
    final generator = _splitPubKey(secp256k1PublicKey(BigInt.one));

    final adversarialScalars = <BigInt>[
      BigInt.one,
      BigInt.two,
      BigInt.from(3),
      BigInt.from(7),
      BigInt.from(8),
      BigInt.from(15),
      BigInt.from(16),
      (BigInt.one << 128) - BigInt.one,
      BigInt.one << 128,
      (BigInt.one << 255) - BigInt.one,
      BigInt.one << 255,
      // Forces digit == -8 in every single 4-bit window AND final carry == 1.
      BigInt.parse(
        '7777777777777777777777777777777777777777777777777777777777777778',
        radix: 16,
      ),
      // Forces carry out of every window.
      BigInt.parse(
        '8888888888888888888888888888888888888888888888888888888888888888',
        radix: 16,
      ),
      BigInt.parse(
        '0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f',
        radix: 16,
      ),
      BigInt.parse(
        'f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0',
        radix: 16,
      ),
      BigInt.parse(
        '7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f',
        radix: 16,
      ),
      BigInt.parse(
        '8080808080808080808080808080808080808080808080808080808080808080',
        radix: 16,
      ),
      // High-nibble 0xf with long carry chains near curve order n.
      _secp256k1N - BigInt.from(0x10000),
      _secp256k1N - BigInt.from(16),
      _secp256k1N - BigInt.from(8),
      _secp256k1N - BigInt.two,
      _secp256k1N - BigInt.one,
    ];

    test(
        'curve equation y^2 == x^3 + 7 (mod p) & web3dart parity for '
        'adversarial high-nibble scalars', () {
      for (final k in adversarialScalars) {
        final pub = secp256k1PublicKey(k);
        final pt = _splitPubKey(pub);

        final lhs = (pt.y * pt.y) % _secp256k1P;
        final rhs = (pt.x * pt.x * pt.x + BigInt.from(7)) % _secp256k1P;
        expect(
          lhs,
          equals(rhs),
          reason: 'Off-curve point for k=0x${k.toRadixString(16)}',
        );
        expect(pt.x >= BigInt.zero && pt.x < _secp256k1P, isTrue);
        expect(pt.y >= BigInt.zero && pt.y < _secp256k1P, isTrue);

        final expected = web3.privateKeyBytesToPublic(_bigIntTo32Bytes(k));
        expect(
          pub,
          orderedEquals(expected),
          reason: 'Parity mismatch for k=0x${k.toRadixString(16)}',
        );
      }
    });

    test(
        'group homomorphism pub(a+b) == pub(a)+pub(b) and additive inverse '
        'pub(n-d) == -pub(d)', () {
      final rng = Random(0x5ec92561);

      // Additive inverse on all adversarial scalars + 50 random scalars.
      for (final d in [
        ...adversarialScalars,
        for (var i = 0; i < 50; i++) _randomScalar(rng),
      ]) {
        final p = _splitPubKey(secp256k1PublicKey(d));
        final negP = _splitPubKey(secp256k1PublicKey(_secp256k1N - d));
        expect(negP.x, equals(p.x));
        expect(negP.y, equals((_secp256k1P - p.y) % _secp256k1P));
      }

      // Homomorphism across 50 random pairs + explicit doubling (a == b).
      for (var i = 0; i < 50; i++) {
        final a = _randomScalar(rng);
        final b = i < 5 ? a : _randomScalar(rng);
        final sum = (a + b) % _secp256k1N;
        if (sum == BigInt.zero) continue;

        final pa = _splitPubKey(secp256k1PublicKey(a));
        final pb = _splitPubKey(secp256k1PublicKey(b));
        final pSum = _splitPubKey(secp256k1PublicKey(sum));
        final expectedSum = _affineAdd(pa, pb);

        expect(pSum.x, equals(expectedSum.x), reason: 'x mismatch at #$i');
        expect(pSum.y, equals(expectedSum.y), reason: 'y mismatch at #$i');
      }
    });

    test(
        '220 random (d, h) pairs: exact RFC 6979 parity with web3dart.sign, '
        'EIP-2 low-s, v in {27,28}, and ecRecover', () {
      final rng = Random(0x69796979);
      var countV27 = 0;
      var countV28 = 0;

      for (var i = 0; i < 220; i++) {
        final d = i < adversarialScalars.length
            ? adversarialScalars[i]
            : _randomScalar(rng);
        final h = _randomBytes(rng, 32);

        final actual = secp256k1Sign(h, d);
        final expected = web3.sign(h, _bigIntTo32Bytes(d));

        expect(actual.r, equals(expected.r), reason: 'r mismatch at #$i');
        expect(actual.s, equals(expected.s), reason: 's mismatch at #$i');
        expect(actual.v, equals(expected.v), reason: 'v mismatch at #$i');

        expect(actual.r > BigInt.zero && actual.r < _secp256k1N, isTrue);
        expect(actual.s > BigInt.zero && actual.s <= _halfN, isTrue);
        expect(actual.v == 27 || actual.v == 28, isTrue);

        if (actual.v == 27) countV27++;
        if (actual.v == 28) countV28++;

        final pub = secp256k1PublicKey(d);
        final recovered = web3.ecRecover(
          h,
          web3.MsgSignature(actual.r, actual.s, actual.v),
        );
        expect(_bytesToBigInt(recovered), equals(_bytesToBigInt(pub)));
      }

      expect(countV27, greaterThan(40));
      expect(countV28, greaterThan(40));
    });

    test(
        'ECDSA algebraic verification across SHA-256 / message edge lengths '
        '(0..128 bytes)', () {
      final rng = Random(0x256256);
      final d = _randomScalar(rng);
      final q = _splitPubKey(secp256k1PublicKey(d));

      // Includes SHA-256 block-padding boundary lengths 55, 56, 63, 64, 119, 120, 128.
      for (final len in [0, 1, 16, 31, 32, 33, 55, 56, 63, 64, 119, 120, 128]) {
        final msg = _randomBytes(rng, len);
        final sig = secp256k1Sign(msg, d);

        expect(sig.r > BigInt.zero && sig.r < _secp256k1N, isTrue);
        expect(sig.s > BigInt.zero && sig.s <= _halfN, isTrue);
        expect(sig.v == 27 || sig.v == 28, isTrue);

        var z = _bytesToBigInt(msg);
        final extraBits = msg.length * 8 - 256;
        if (extraBits > 0) z >>= extraBits;
        z %= _secp256k1N;

        final w = sig.s.modInverse(_secp256k1N);
        final u1 = (z * w) % _secp256k1N;
        final u2 = (sig.r * w) % _secp256k1N;
        final p1 = _affineScalarMult(generator, u1);
        final p2 = _affineScalarMult(q, u2);
        final rPoint =
            p1 == null ? p2! : (p2 == null ? p1 : _affineAdd(p1, p2));

        expect(
          rPoint.x % _secp256k1N,
          equals(sig.r),
          reason: 'ECDSA verification failed for message length $len',
        );
      }
    });

    test('EIP-7702 authorization signing matches web3dart and ecRecovers EOA',
        () async {
      final keys = [
        '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80',
        '0x${(_secp256k1N - BigInt.one).toRadixString(16)}',
        '0x0000000000000000000000000000000000000000000000000000000000000001',
      ];
      final target = EthereumAddress.fromHex(
        '0xe6Cae83BdE06E4c305530e199D7217f42808555B',
      );

      for (final key in keys) {
        final owner = PrivateKeyOwner(key);
        for (final chainId in [
          BigInt.zero,
          BigInt.one,
          BigInt.from(11155111),
        ]) {
          for (final nonce in [BigInt.zero, BigInt.one, BigInt.from(255)]) {
            final auth = await Eip7702Authorization.sign(
              chainId: chainId,
              contractAddress: target,
              nonce: nonce,
              privateKey: key,
            );

            final expectedHash = web3.keccak256(
              Uint8List.fromList([
                0x05,
                ...web3.encode([chainId, target.value, nonce]),
              ]),
            );
            final expectedSig = web3.sign(expectedHash, Hex.decode(key));

            expect(
              auth.r,
              equals(Hex.fromBigInt(expectedSig.r, byteLength: 32)),
            );
            expect(
              auth.s,
              equals(Hex.fromBigInt(expectedSig.s, byteLength: 32)),
            );
            expect(auth.v, equals(expectedSig.v));

            final recoveredPub = web3.ecRecover(
              expectedHash,
              web3.MsgSignature(
                Hex.toBigInt(auth.r),
                Hex.toBigInt(auth.s),
                auth.v,
              ),
            );
            final paddedPub = _bigIntTo32Bytes(
              _bytesToBigInt(recoveredPub) >> 256,
            );
            final paddedPubY = _bigIntTo32Bytes(
              _bytesToBigInt(recoveredPub) & ((BigInt.one << 256) - BigInt.one),
            );
            final fullPub = Uint8List(64)
              ..setRange(0, 32, paddedPub)
              ..setRange(32, 64, paddedPubY);
            final recoveredAddr = EthereumAddress(
              web3.keccak256(fullPub).sublist(12),
            );
            expect(recoveredAddr, equals(owner.address));
          }
        }
      }
    });

    test('PrivateKeyOwner.publicKey mutation isolation', () async {
      final owner = PrivateKeyOwner(
        '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80',
      );
      final pub1 = owner.publicKey;
      final snapshot = Uint8List.fromList(pub1);
      final originalSig = await owner.signRawHash(Hex.zero32);

      // Mutate the returned buffer aggressively BEFORE reading address.
      pub1.fillRange(0, pub1.length, 0xff);

      expect(owner.publicKey, orderedEquals(snapshot));
      expect(
        owner.address,
        equals(EthereumAddress(web3.keccak256(snapshot).sublist(12))),
      );
      expect(await owner.signRawHash(Hex.zero32), equals(originalSig));
    });
  });

  // =========================================================================
  // 2. Keccak-256 exhaustive boundary invariants
  // =========================================================================
  group('Keccak-256 exhaustive boundary invariants', () {
    test('every byte length 0..300 matches web3dart.keccak256', () {
      final rng = Random(0x4eccac);
      for (var len = 0; len <= 300; len++) {
        final input = _randomBytes(rng, len);
        expect(
          fastKeccak256(input),
          orderedEquals(web3.keccak256(input)),
          reason: 'Mismatch at length=$len',
        );
      }
    });

    test('unaligned subviews (offsetInBytes 1..15) across rate boundaries', () {
      final rng = Random(0x136272);
      final backing = _randomBytes(rng, 400);

      for (var offset = 1; offset <= 15; offset++) {
        for (final len in [0, 1, 7, 8, 135, 136, 137, 271, 272, 273]) {
          final view = Uint8List.sublistView(backing, offset, offset + len);
          final copy = Uint8List.fromList(view);
          expect(
            fastKeccak256(view),
            orderedEquals(web3.keccak256(copy)),
            reason: 'Mismatch at offset=$offset, length=$len',
          );
        }
      }
    });

    test('adversarial byte patterns at rate-boundary lengths', () {
      for (final byteVal in [0x00, 0x01, 0x55, 0x80, 0x81, 0xaa, 0xff]) {
        for (final len in [0, 1, 135, 136, 137, 271, 272, 273]) {
          final input = Uint8List(len)..fillRange(0, len, byteVal);
          expect(
            fastKeccak256(input),
            orderedEquals(web3.keccak256(input)),
            reason:
                'Mismatch for byte=0x${byteVal.toRadixString(16)}, len=$len',
          );
        }
      }
    });

    test('UTF-8 multi-byte strings hitting exact rate boundaries', () {
      final samples = <String>[
        '',
        'a' * 135,
        'a' * 136,
        'a' * 137,
        // 3-byte UTF-8 chars: 45 * 3 = 135 bytes; + 'a' = 136; + 'ab' = 137
        '中' * 45,
        '${'中' * 45}a',
        '${'中' * 45}ab',
        // 4-byte emoji: 34 * 4 = 136 bytes
        '🚀' * 34,
        '🚀' * 34 + '!',
      ];
      for (final s in samples) {
        expect(
          fastKeccak256Utf8(s),
          orderedEquals(web3.keccakUtf8(s)),
          reason: 'UTF-8 mismatch for byteLen=${utf8.encode(s).length}',
        );
      }
    });
  });

  // =========================================================================
  // 3. ABI & EIP-712 & UserOp Hash & ERC-20 formal invariants
  // =========================================================================
  group('ABI encoder cache, validation & round-trip invariants', () {
    test('cache saturation (>600 distinct signatures) preserves exact results',
        () {
      final addr = EthereumAddress.fromHex(
        '0x1111111111111111111111111111111111111111',
      );
      final firstSelector = AbiEncoder.functionSelector('fn0(address,uint256)');
      final firstEncoded = AbiEncoder.encodeFunctionData(
        'fn0(address,uint256)',
        [addr, BigInt.from(42)],
      );

      for (var i = 0; i < 620; i++) {
        final sig = 'fn$i(address,uint256)';
        final expectedSelector = Hex.fromBytes(
          web3.keccakUtf8(sig).sublist(0, 4),
        );
        expect(AbiEncoder.functionSelector(sig), equals(expectedSelector));

        final data = AbiEncoder.encodeFunctionData(sig, [addr, BigInt.from(i)]);
        expect(data.startsWith(expectedSelector), isTrue);

        final decoded = AbiEncoder.decodeFunctionData(sig, data);
        expect(decoded[0], equals(addr));
        expect(decoded[1], equals(BigInt.from(i)));

        final paramTypes = [
          'uint${8 * ((i % 32) + 1)}',
          'bytes${(i % 32) + 1}',
          'string',
        ];
        final bytesVal = Uint8List((i % 32) + 1)
          ..fillRange(0, (i % 32) + 1, i & 0xff);
        final pEncoded = AbiEncoder.encodeParameters(
          paramTypes,
          [BigInt.from(i % 128), bytesVal, 'val-$i'],
        );
        final pDecoded = AbiEncoder.decodeParameters(paramTypes, pEncoded);
        expect(pDecoded[0], equals(BigInt.from(i % 128)));
        expect(pDecoded[1], orderedEquals(bytesVal));
        expect(pDecoded[2], equals('val-$i'));
      }

      // Re-query after eviction (>512 entries cleared cache) — must match!
      expect(
        AbiEncoder.functionSelector('fn0(address,uint256)'),
        equals(firstSelector),
      );
      expect(
        AbiEncoder.encodeFunctionData(
          'fn0(address,uint256)',
          [addr, BigInt.from(42)],
        ),
        equals(firstEncoded),
      );
    });

    test('empty parameters & empty function signatures round-trip cleanly', () {
      expect(AbiEncoder.encodeParameters([], []), equals('0x'));
      expect(AbiEncoder.decodeParameters([], '0x'), isEmpty);

      final sel = AbiEncoder.functionSelector('ping()');
      expect(AbiEncoder.encodeFunctionData('ping()'), equals(sel));
      expect(AbiEncoder.encodeFunctionData('ping()', []), equals(sel));
      expect(AbiEncoder.decodeFunctionData('ping()', sel), isEmpty);
    });

    test(
        'randomized round-trip across nested tuples, arrays, dynamic & static '
        'types', () {
      final rng = Random(0xab1ab1);
      final types = [
        'address',
        'uint256',
        'int128',
        'bool',
        'bytes',
        'string',
        'bytes4',
        '(address,uint64,bytes)[]',
        'uint16[3]',
      ];

      for (var i = 0; i < 40; i++) {
        final addr = EthereumAddress(_randomBytes(rng, 20));
        final u256 = _bytesToBigInt(_randomBytes(rng, 32));
        final rawI128 = _bytesToBigInt(_randomBytes(rng, 16));
        final i128 = rawI128 >= (BigInt.one << 127)
            ? rawI128 - (BigInt.one << 128)
            : rawI128;
        final flag = rng.nextBool();
        final dynBytes = _randomBytes(rng, rng.nextInt(70));
        final text = 'item-$i-€-🚀';
        final b4 = _randomBytes(rng, 4);
        final tupleList = [
          for (var j = 0; j < rng.nextInt(4); j++)
            [
              EthereumAddress(_randomBytes(rng, 20)),
              BigInt.from(rng.nextInt(1 << 20)),
              _randomBytes(rng, rng.nextInt(40)),
            ],
        ];
        final fixedArr = [
          BigInt.from(rng.nextInt(65536)),
          BigInt.from(rng.nextInt(65536)),
          BigInt.from(rng.nextInt(65536)),
        ];

        final values = [
          addr,
          u256,
          i128,
          flag,
          dynBytes,
          text,
          b4,
          tupleList,
          fixedArr,
        ];

        final encoded = AbiEncoder.encodeParameters(types, values);
        final decoded = AbiEncoder.decodeParameters(types, encoded);

        expect(decoded[0], equals(addr));
        expect(decoded[1], equals(u256));
        expect(decoded[2], equals(i128));
        expect(decoded[3], equals(flag));
        expect(decoded[4], orderedEquals(dynBytes));
        expect(decoded[5], equals(text));
        expect(decoded[6], orderedEquals(b4));
        expect((decoded[7] as List<dynamic>).length, equals(tupleList.length));
        for (var j = 0; j < tupleList.length; j++) {
          final decTup = (decoded[7] as List<dynamic>)[j] as List<dynamic>;
          expect(decTup[0], equals(tupleList[j][0]));
          expect(decTup[1], equals(tupleList[j][1]));
          expect(decTup[2], orderedEquals(tupleList[j][2] as Uint8List));
        }
        expect(decoded[8], orderedEquals(fixedArr));
      }
    });

    test(
        'validation invariants reject invalid types, ranges, lengths & '
        'signatures', () {
      for (final badType in [
        'uint7',
        'int264',
        'uint0',
        'int0',
        'bytes0',
        'bytes33',
        'fixed',
        'unknown',
      ]) {
        expect(
          () => AbiEncoder.encodeParameters([badType], [BigInt.zero]),
          throwsArgumentError,
          reason: 'Should reject invalid type $badType',
        );
      }

      expect(
        () => AbiEncoder.encodeParameters(['uint8'], [-1]),
        throwsArgumentError,
      );
      expect(
        () => AbiEncoder.encodeParameters(['uint8'], [256]),
        throwsArgumentError,
      );
      expect(
        () => AbiEncoder.encodeParameters(['int8'], [-129]),
        throwsArgumentError,
      );
      expect(
        () => AbiEncoder.encodeParameters(['int8'], [128]),
        throwsArgumentError,
      );
      expect(
        () => AbiEncoder.encodeParameters(['bytes4'], ['0x0102030405']),
        throwsArgumentError,
      );
      expect(
        () => AbiEncoder.encodeParameters([
          'uint256[2]',
        ], [
          [BigInt.one],
        ]),
        throwsArgumentError,
      );
      expect(
        () => AbiEncoder.encodeParameters([
          '(uint256,address)',
        ], [
          [BigInt.one],
        ]),
        throwsArgumentError,
      );
      for (final badSig in ['noParens', '(uint256)', 'foo(uint256', 'foo)(']) {
        expect(
          () => AbiEncoder.encodeFunctionData(badSig, []),
          throwsArgumentError,
          reason: 'Should reject invalid signature $badSig',
        );
      }
      expect(
        () => AbiEncoder.decodeFunctionData('foo()', '0x12345678'),
        throwsArgumentError,
      );
    });
  });

  group('EIP-712 formal invariants', () {
    final domain = TypedDataDomain(
      name: 'FormalAudit',
      version: '1',
      chainId: BigInt.one,
      verifyingContract: EthereumAddress.fromHex(
        '0xCcCCccccCCCCcCCCCCCcCcCccCcCCCcCcccccccC',
      ),
    );

    test('exhaustive int8..int256 & uint8..uint256 two-complement & bounds',
        () {
      for (var bits = 8; bits <= 256; bits += 8) {
        final signedType = 'int$bits';
        final unsignedType = 'uint$bits';
        final sMin = -(BigInt.one << (bits - 1));
        final sMax = (BigInt.one << (bits - 1)) - BigInt.one;
        final uMax = (BigInt.one << bits) - BigInt.one;

        // Signed valid values match spec encoder.
        for (final val in [sMin, -BigInt.one, BigInt.zero, BigInt.one, sMax]) {
          final td = TypedData(
            domain: domain,
            types: {
              'Box': [TypedDataField(name: 'v', type: signedType)],
            },
            primaryType: 'Box',
            message: {'v': val},
          );
          expect(
            hashTypedData(td),
            equals(_specHashTypedData(td)),
            reason: '$signedType mismatch for $val',
          );
        }

        // Signed out-of-range rejected.
        for (final bad in [sMin - BigInt.one, sMax + BigInt.one]) {
          final td = TypedData(
            domain: domain,
            types: {
              'Box': [TypedDataField(name: 'v', type: signedType)],
            },
            primaryType: 'Box',
            message: {'v': bad},
          );
          expect(
            () => hashTypedData(td),
            throwsArgumentError,
            reason: '$signedType should reject $bad',
          );
        }

        // Unsigned valid values match spec encoder.
        for (final val in [BigInt.zero, BigInt.one, uMax]) {
          final td = TypedData(
            domain: domain,
            types: {
              'Box': [TypedDataField(name: 'v', type: unsignedType)],
            },
            primaryType: 'Box',
            message: {'v': val},
          );
          expect(
            hashTypedData(td),
            equals(_specHashTypedData(td)),
            reason: '$unsignedType mismatch for $val',
          );
        }

        // Unsigned out-of-range rejected.
        for (final bad in [-BigInt.one, uMax + BigInt.one]) {
          final td = TypedData(
            domain: domain,
            types: {
              'Box': [TypedDataField(name: 'v', type: unsignedType)],
            },
            primaryType: 'Box',
            message: {'v': bad},
          );
          expect(
            () => hashTypedData(td),
            throwsArgumentError,
            reason: '$unsignedType should reject $bad',
          );
        }
      }
    });

    test(
        'exhaustive bytes1..bytes32 right-padding, Uint8List, empty & overflow',
        () {
      for (var n = 1; n <= 32; n++) {
        final type = 'bytes$n';
        final exactBytes = Uint8List.fromList(
          List<int>.generate(n, (i) => (i * 17 + 1) & 0xff),
        );
        final exactHex = Hex.fromBytes(exactBytes);
        final shortHex =
            n == 1 ? '0x' : Hex.fromBytes(exactBytes.sublist(0, 1));
        final oddHex = '0xabc'.substring(0, min(5, 2 + n * 2));

        for (final val in <dynamic>[
          exactBytes,
          exactBytes.toList(),
          exactHex,
          shortHex,
          oddHex,
          '0x',
        ]) {
          final td = TypedData(
            domain: domain,
            types: {
              'Box': [TypedDataField(name: 'b', type: type)],
            },
            primaryType: 'Box',
            message: {'b': val},
          );
          expect(
            hashTypedData(td),
            equals(_specHashTypedData(td)),
            reason: '$type mismatch for $val',
          );
        }

        // Overflow rejected for both String and Uint8List.
        final tooLongBytes = Uint8List(n + 1)..fillRange(0, n + 1, 0xaa);
        for (final bad in <dynamic>[
          tooLongBytes,
          Hex.fromBytes(tooLongBytes),
        ]) {
          final td = TypedData(
            domain: domain,
            types: {
              'Box': [TypedDataField(name: 'b', type: type)],
            },
            primaryType: 'Box',
            message: {'b': bad},
          );
          expect(
            () => hashTypedData(td),
            throwsArgumentError,
            reason: '$type should reject ${n + 1} bytes',
          );
        }
      }
    });

    test(
        'nested structs, arrays, empty arrays, UTF-8 strings, bool & address '
        'match spec encoder', () {
      final addr = EthereumAddress.fromHex(
        '0x1234567890123456789012345678901234567890',
      );
      final td = TypedData(
        domain: TypedDataDomain(
          name: 'Héllo 🌍',
          version: '2',
          chainId: BigInt.from(8453),
          verifyingContract: addr,
          salt: '0x${'ab' * 32}',
        ),
        types: {
          'Envelope': [
            const TypedDataField(name: 'sender', type: 'address'),
            const TypedDataField(name: 'senderStr', type: 'address'),
            const TypedDataField(name: 'active', type: 'bool'),
            const TypedDataField(name: 'disabled', type: 'bool'),
            const TypedDataField(name: 'label', type: 'string'),
            const TypedDataField(name: 'rawBytes', type: 'bytes'),
            const TypedDataField(name: 'rawHex', type: 'bytes'),
            const TypedDataField(name: 'items', type: 'Item[]'),
            const TypedDataField(name: 'emptyItems', type: 'Item[]'),
            const TypedDataField(name: 'nums', type: 'int24[]'),
          ],
          'Item': [
            const TypedDataField(name: 'id', type: 'uint40'),
            const TypedDataField(name: 'note', type: 'string'),
          ],
        },
        primaryType: 'Envelope',
        message: {
          'sender': addr,
          'senderStr': addr.checksummed,
          'active': true,
          'disabled': false,
          'label': '日本語テスト 🚀 café',
          'rawBytes': Uint8List.fromList([1, 2, 3, 4, 5]),
          'rawHex': '0xdeadbeef',
          'items': [
            {'id': BigInt.from(1), 'note': 'first'},
            {'id': BigInt.from(2), 'note': 'second ✨'},
          ],
          'emptyItems': <Map<String, dynamic>>[],
          'nums': [-8388608, -1, 0, 1, 8388607],
        },
      );

      expect(hashTypedData(td), equals(_specHashTypedData(td)));

      // Non-bool rejection for bool field.
      final badBool = TypedData(
        domain: domain,
        types: {
          'Flag': [const TypedDataField(name: 'f', type: 'bool')],
        },
        primaryType: 'Flag',
        message: {'f': 1},
      );
      expect(() => hashTypedData(badBool), throwsA(isA<TypeError>()));
    });

    test('getUserOperationHash extreme uint128/uint256 & EIP-7702 invariants',
        () {
      final sender = EthereumAddress.fromHex(
        '0x1234567890123456789012345678901234567890',
      );
      final delegation = EthereumAddress.fromHex(
        '0xe6Cae83BdE06E4c305530e199D7217f42808555B',
      );
      final maxU256 = _two256 - BigInt.one;
      final maxU128 = _two128 - BigInt.one;

      // v0.6 with max uint256 everywhere.
      final opV06 = UserOperationV06(
        sender: sender,
        nonce: maxU256,
        initCode: '0x',
        callData: '0x1234',
        callGasLimit: maxU256,
        verificationGasLimit: maxU256,
        preVerificationGas: maxU256,
        maxFeePerGas: maxU256,
        maxPriorityFeePerGas: maxU256,
        paymasterAndData: '0x',
      );
      final h06 = getUserOperationHash(
        userOperation: opV06,
        entryPointAddress: EntryPointAddresses.v06,
        entryPointVersion: EntryPointVersion.v06,
        chainId: maxU256,
      );
      expect(Hex.byteLength(h06), equals(32));

      // v0.7 & v0.8 with max uint128 gas fields & max uint256 nonce/preVerifGas.
      final opV07 = UserOperationV07(
        sender: sender,
        nonce: maxU256,
        factory: eip7702FactoryMarkerAddress,
        factoryData: '0xabcdef',
        callData: '0x1234',
        callGasLimit: maxU128,
        verificationGasLimit: maxU128,
        preVerificationGas: maxU256,
        maxFeePerGas: maxU128,
        maxPriorityFeePerGas: maxU128,
      );

      final h07NoDel = getUserOperationHash(
        userOperation: opV07,
        entryPointAddress: EntryPointAddresses.v07,
        entryPointVersion: EntryPointVersion.v07,
        chainId: BigInt.one,
      );
      final h07WithDel = getUserOperationHash(
        userOperation: opV07,
        entryPointAddress: EntryPointAddresses.v07,
        entryPointVersion: EntryPointVersion.v07,
        chainId: BigInt.one,
        eip7702DelegationAddress: delegation,
      );
      expect(h07NoDel, isNot(equals(h07WithDel)));

      final h08WithDel = getUserOperationHash(
        userOperation: opV07,
        entryPointAddress: EntryPointAddresses.v08,
        entryPointVersion: EntryPointVersion.v08,
        chainId: BigInt.one,
        eip7702DelegationAddress: delegation,
      );
      expect(
        h08WithDel,
        equals(
          _specHashTypedData(
            getUserOperationTypedData(
              userOperation: opV07,
              entryPointAddress: EntryPointAddresses.v08,
              chainId: BigInt.one,
              eip7702DelegationAddress: delegation,
            ),
          ),
        ),
      );

      // Overflow & negative rejection.
      expect(
        () => getUserOperationHash(
          userOperation: opV07.copyWith(callGasLimit: _two128),
          entryPointAddress: EntryPointAddresses.v07,
          entryPointVersion: EntryPointVersion.v07,
          chainId: BigInt.one,
        ),
        throwsArgumentError,
      );
      expect(
        () => getUserOperationHash(
          userOperation: opV07.copyWith(nonce: -BigInt.one),
          entryPointAddress: EntryPointAddresses.v07,
          entryPointVersion: EntryPointVersion.v07,
          chainId: BigInt.one,
        ),
        throwsArgumentError,
      );
      expect(
        () => getUserOperationHash(
          userOperation: opV06,
          entryPointAddress: EntryPointAddresses.v07,
          entryPointVersion: EntryPointVersion.v07,
          chainId: BigInt.one,
        ),
        throwsArgumentError,
      );
    });

    test('ERC-20 storage slot overrides match independent keccak(abi.encode)',
        () {
      final token = EthereumAddress.fromHex(
        '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
      );
      final owner = EthereumAddress.fromHex(
        '0x1111111111111111111111111111111111111111',
      );
      final spender = EthereumAddress.fromHex(
        '0x2222222222222222222222222222222222222222',
      );

      for (final slot in [BigInt.zero, BigInt.from(10), _two256 - BigInt.one]) {
        final bal = erc20BalanceOverride(
          token: token,
          owner: owner,
          slot: slot,
        );
        final expectedBalSlot = Hex.fromBytes(
          web3.keccak256(
            Hex.decode(
              AbiEncoder.encodeParameters(
                ['address', 'uint256'],
                [owner, slot],
              ),
            ),
          ),
        );
        expect(bal.single.stateDiff!.single.slot, equals(expectedBalSlot));

        final allow = erc20AllowanceOverride(
          token: token,
          owner: owner,
          spender: spender,
          slot: slot,
        );
        final expectedAllowSlot = Hex.fromBytes(
          web3.keccak256(
            Hex.decode(
              AbiEncoder.encodeParameters(
                ['address', 'bytes32'],
                [spender, expectedBalSlot],
              ),
            ),
          ),
        );
        expect(allow.single.stateDiff!.single.slot, equals(expectedAllowSlot));
      }

      expect(
        () => erc20BalanceOverride(
          token: token,
          owner: owner,
          slot: -BigInt.one,
        ),
        throwsArgumentError,
      );
    });
  });

  // =========================================================================
  // 4. Concurrency & failure-injection runtime invariants
  // =========================================================================
  group('Concurrency & failure-injection runtime invariants', () {
    const key1 =
        '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80';
    const key2 =
        '0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d';
    const key3 =
        '0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a';
    const key4 =
        '0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318';

    final recipient = EthereumAddress.fromHex(
      '0x9999999999999999999999999999999999999999',
    );
    final mockAccountAddr = EthereumAddress.fromHex(
      '0x1234567890123456789012345678901234567890',
    );

    test(
        'prepareUserOperationWithAuth: triple concurrent RPC failures leak '
        'zero unhandled errors', () async {
      await _assertNoUnhandledZoneErrors(() async {
        final account = createSafeSmartAccount(
          owners: [PrivateKeyOwner(key1)],
          chainId: BigInt.one,
          address: mockAccountAddr,
        );
        final publicClient = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final method = body['method'] as String;
            // Stagger failures so each future rejects at a distinct time.
            final delayMs = switch (method) {
              'eth_getCode' => 2,
              'eth_call' => 6,
              'eth_gasPrice' => 10,
              _ => 4,
            };
            await Future<void>.delayed(Duration(milliseconds: delayMs));
            return _rpcError(body['id'], -32000, '$method failed');
          }),
        );
        final bundler = createBundlerClient(
          url: 'https://bundler.example.com',
          entryPoint: EntryPointAddresses.v07,
          httpClient: MockClient((r) async => _rpcResult(1, null)),
        );
        final client = createSmartAccountClient(
          account: account,
          bundler: bundler,
          publicClient: publicClient,
        );

        await expectLater(
          client.prepareUserOperationWithAuth(
            calls: [Call(to: recipient, value: BigInt.one)],
          ),
          throwsA(isA<BundlerRpcError>()),
        );
      });
    });

    test(
        'prepareUserOperationV06: triple concurrent RPC failures leak zero '
        'unhandled errors', () async {
      await _assertNoUnhandledZoneErrors(() async {
        final account = createSafeSmartAccount(
          owners: [PrivateKeyOwner(key1)],
          chainId: BigInt.one,
          entryPointVersion: EntryPointVersion.v06,
          address: mockAccountAddr,
        );
        final publicClient = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final method = body['method'] as String;
            final delayMs = method == 'eth_getCode' ? 8 : 2;
            await Future<void>.delayed(Duration(milliseconds: delayMs));
            return _rpcError(body['id'], -32001, '$method v06 failed');
          }),
        );
        final bundler = createBundlerClient(
          url: 'https://bundler.example.com',
          entryPoint: EntryPointAddresses.v06,
          httpClient: MockClient((r) async => _rpcResult(1, null)),
        );
        final client = createSmartAccountClient(
          account: account,
          bundler: bundler,
          publicClient: publicClient,
        );

        await expectLater(
          client.prepareUserOperationV06(
            calls: [Call(to: recipient, value: BigInt.one)],
          ),
          throwsA(isA<BundlerRpcError>()),
        );
      });
    });

    test(
        'prepareUserOperationWithAuth: EIP-7702 sender override & partial '
        'overrides behave identically to spec', () async {
      final account = createEip7702SimpleSmartAccount(
        owner: PrivateKeyEip7702Owner(key1),
        chainId: BigInt.one,
      );
      final eoaAddress = await account.getAddress();
      final otherSender = EthereumAddress.fromHex(
        '0x3333333333333333333333333333333333333333',
      );

      Future<({PreparedUserOperation prepared, List<String> getCodeTargets})>
          runCase({
        required Map<String, String> codeByAddr,
        EthereumAddress? senderOverride,
        EthereumAddress? factoryOverride,
        String? factoryDataOverride,
        BigInt? maxFeePerGas,
        BigInt? maxPriorityFeePerGas,
        BigInt? nonceOverride,
      }) async {
        final getCodeTargets = <String>[];
        final publicClient = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final method = body['method'] as String;
            final params = body['params'] as List<dynamic>? ?? const [];
            return switch (method) {
              'eth_getCode' => () {
                  final target = (params[0] as String).toLowerCase();
                  getCodeTargets.add(target);
                  return _rpcResult(body['id'], codeByAddr[target] ?? '0x');
                }(),
              'eth_getTransactionCount' => _rpcResult(body['id'], '0x5'),
              'eth_call' => _rpcResult(
                  body['id'],
                  Hex.fromBigInt(BigInt.from(7), byteLength: 32),
                ),
              'eth_gasPrice' => _rpcResult(body['id'], '0x3b9aca00'), // 1 gwei
              'eth_maxPriorityFeePerGas' =>
                _rpcResult(body['id'], '0x5f5e100'), // 0.1 gwei
              _ => _rpcResult(body['id'], null),
            };
          }),
        );
        final bundler = createBundlerClient(
          url: 'https://bundler.example.com',
          entryPoint: EntryPointAddresses.v08,
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            return _rpcResult(body['id'], {
              'preVerificationGas': '0x5208',
              'verificationGasLimit': '0x186a0',
              'callGasLimit': '0x186a0',
            });
          }),
        );
        final client = createSmartAccountClient(
          account: account,
          bundler: bundler,
          publicClient: publicClient,
        );
        final prepared = await client.prepareUserOperationWithAuth(
          calls: [Call(to: recipient, value: BigInt.one)],
          sender: senderOverride,
          factory: factoryOverride,
          factoryData: factoryDataOverride,
          maxFeePerGas: maxFeePerGas,
          maxPriorityFeePerGas: maxPriorityFeePerGas,
          nonce: nonceOverride,
        );
        return (prepared: prepared, getCodeTargets: getCodeTargets);
      }

      // Case A: sender override != EOA, sender undeployed, EOA undelegated.
      final resA = await runCase(
        codeByAddr: {otherSender.hex: '0x', eoaAddress.hex: '0x'},
        senderOverride: otherSender,
        maxFeePerGas: BigInt.from(999), // only maxFee overridden
      );
      expect(
        resA.getCodeTargets,
        unorderedEquals([otherSender.hex, eoaAddress.hex]),
      );
      expect(resA.prepared.authorization, isNotNull);
      expect(resA.prepared.userOp.factory, equals(eip7702FactoryMarkerAddress));
      expect(resA.prepared.userOp.maxFeePerGas, equals(BigInt.from(999)));
      // Priority fee falls back to 2x 0.1 gwei.
      expect(
        resA.prepared.userOp.maxPriorityFeePerGas,
        equals(BigInt.from(200000000)),
      );

      // Case B: sender override != EOA, sender ALREADY deployed, EOA undelegated.
      final resB = await runCase(
        codeByAddr: {otherSender.hex: '0x6080604052', eoaAddress.hex: '0x'},
        senderOverride: otherSender,
        maxPriorityFeePerGas: BigInt.from(777), // only priorityFee overridden
        nonceOverride: BigInt.from(99),
      );
      expect(resB.prepared.authorization, isNotNull);
      expect(resB.prepared.userOp.factory, isNull);
      expect(resB.prepared.userOp.nonce, equals(BigInt.from(99)));
      expect(
        resB.prepared.userOp.maxFeePerGas,
        equals(BigInt.from(2000000000)),
      );
      expect(
        resB.prepared.userOp.maxPriorityFeePerGas,
        equals(BigInt.from(777)),
      );

      // Case C: sender override == EOA -> reuses single eth_getCode call!
      final resC = await runCase(
        codeByAddr: {eoaAddress.hex: '0x'},
        senderOverride: eoaAddress,
        maxFeePerGas: BigInt.from(100),
        maxPriorityFeePerGas: BigInt.from(10),
      );
      expect(resC.getCodeTargets, equals([eoaAddress.hex]));
      expect(resC.prepared.authorization, isNotNull);

      // Case D: sender override != EOA + partial factory override -> skips
      // sender eth_getCode, still checks EOA delegation!
      final resD = await runCase(
        codeByAddr: {otherSender.hex: '0x', eoaAddress.hex: '0x'},
        senderOverride: otherSender,
        factoryDataOverride: '0xabcd',
        maxFeePerGas: BigInt.from(100),
        maxPriorityFeePerGas: BigInt.from(10),
      );
      expect(resD.getCodeTargets, equals([eoaAddress.hex]));
      expect(resD.prepared.userOp.factory, isNull);
      expect(resD.prepared.userOp.factoryData, equals('0xabcd'));
      expect(resD.prepared.authorization, isNotNull);
    });

    test(
        'PublicClient.getFeeData: dual failure & early priority-fee failure '
        'leak zero unhandled errors', () async {
      await _assertNoUnhandledZoneErrors(() async {
        // Both fail concurrently (priority fee fails with RPC error, gasPrice fails later).
        final bothFail = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final method = body['method'] as String;
            await Future<void>.delayed(
              Duration(milliseconds: method == 'eth_gasPrice' ? 8 : 2),
            );
            return _rpcError(body['id'], -32000, '$method error');
          }),
        );
        await expectLater(
          bothFail.getFeeData(),
          throwsA(isA<BundlerRpcError>()),
        );

        // Non-Exception Error in priority fee + Exception in gasPrice concurrently.
        final errorAndException = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final method = body['method'] as String;
            if (method == 'eth_maxPriorityFeePerGas') {
              await Future<void>.delayed(const Duration(milliseconds: 5));
              throw StateError('unexpected priority fee error');
            }
            await Future<void>.delayed(const Duration(milliseconds: 2));
            return _rpcError(body['id'], -32000, 'gasPrice error');
          }),
        );
        await expectLater(
          errorAndException.getFeeData(),
          throwsA(anyOf(isA<BundlerRpcError>(), isA<StateError>())),
        );

        // Priority fee fails BEFORE gasPrice resolves -> graceful null fallback.
        final priorityFailsFast = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final method = body['method'] as String;
            if (method == 'eth_maxPriorityFeePerGas') {
              return _rpcError(body['id'], -32601, 'Method not found');
            }
            await Future<void>.delayed(const Duration(milliseconds: 8));
            return _rpcResult(body['id'], '0x3b9aca00');
          }),
        );
        final feeData = await priorityFailsFast.getFeeData();
        expect(feeData.gasPrice, equals(BigInt.from(1000000000)));
        expect(feeData.maxPriorityFeePerGas, isNull);
      });
    });

    test(
        'getInstalledModulesOfType: preserves order under shuffled delays '
        '& leaks zero unhandled errors on multi-failure', () async {
      await _assertNoUnhandledZoneErrors(() async {
        final candidates = [
          for (var i = 1; i <= 8; i++)
            EthereumAddress.fromHex(
              '0x${(0xaa00 + i).toRadixString(16).padLeft(40, '0')}',
            ),
        ];
        final installedSet = {
          candidates[0],
          candidates[3],
          candidates[5],
          candidates[7],
        };
        final delaysMs = [14, 2, 10, 1, 12, 4, 8, 0];

        var callIdx = 0;
        final orderedClient = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final idx = callIdx++;
            final tx =
                (body['params'] as List<dynamic>)[0] as Map<String, dynamic>;
            final callData = tx['data'] as String;
            await Future<void>.delayed(Duration(milliseconds: delaysMs[idx]));
            final decoded = AbiEncoder.decodeFunctionData(
              'isModuleInstalled(uint256,address,bytes)',
              callData,
            );
            final moduleAddr = decoded[1] as EthereumAddress;
            final isInstalled = installedSet.contains(moduleAddr);
            return _rpcResult(
              body['id'],
              AbiEncoder.encodeBool(value: isInstalled),
            );
          }),
        );

        final found = await getInstalledModulesOfType(
          publicClient: orderedClient,
          account: mockAccountAddr,
          moduleType: Erc7579ModuleType.validator,
          candidateModules: candidates,
        );
        expect(
          found,
          orderedEquals(
            [candidates[0], candidates[3], candidates[5], candidates[7]],
          ),
        );

        // Multi-failure (all return '0x' -> StateError concurrently).
        final failingClient = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            await Future<void>.delayed(const Duration(milliseconds: 2));
            return _rpcResult(body['id'], '0x');
          }),
        );
        await expectLater(
          getInstalledModulesOfType(
            publicClient: failingClient,
            account: mockAccountAddr,
            moduleType: Erc7579ModuleType.validator,
            candidateModules: candidates.sublist(0, 4),
          ),
          throwsStateError,
        );
      });
    });

    test(
        'prepareUserOperationForErc20Paymaster: null paymaster, dual failure '
        '& sync getAddress throw leak zero unhandled errors', () async {
      final token = EthereumAddress.fromHex(
        '0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238',
      );
      final account = createSafeSmartAccount(
        owners: [PrivateKeyOwner(key1)],
        chainId: BigInt.from(11155111),
        address: mockAccountAddr,
      );

      PimlicoClient makePimlico({bool failQuotes = false}) =>
          createPimlicoClient(
            url: 'https://pimlico.example.com',
            entryPoint: EntryPointAddresses.v07,
            httpClient: MockClient((request) async {
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              final method = body['method'] as String;
              if (method == 'eth_chainId') {
                return _rpcResult(body['id'], '0xaa36a7');
              }
              if (failQuotes) {
                await Future<void>.delayed(const Duration(milliseconds: 5));
                return _rpcError(body['id'], -32000, 'quotes failed');
              }
              return _rpcResult(body['id'], {
                'quotes': [
                  {
                    'token': token.hex,
                    'paymaster': '0x888888888888Ec68A58AB8094Cc1AD20Ba3D2402',
                    'postOpGas': '0x124f8',
                    'exchangeRate': '0xba2c2b15',
                  },
                ],
              });
            }),
          );

      await _assertNoUnhandledZoneErrors(() async {
        // 1. paymaster == null fails cleanly with StateError after concurrent wait.
        final publicOk = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final method = body['method'] as String;
            return switch (method) {
              'eth_getCode' => _rpcResult(body['id'], '0x6080604052'),
              'eth_call' => _rpcResult(body['id'], Hex.zero32),
              _ => _rpcResult(body['id'], null),
            };
          }),
        );
        final bundlerOk = createBundlerClient(
          url: 'https://bundler.example.com',
          entryPoint: EntryPointAddresses.v07,
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            return _rpcResult(body['id'], {
              'preVerificationGas': '0x5208',
              'verificationGasLimit': '0x186a0',
              'callGasLimit': '0x186a0',
            });
          }),
        );
        final clientNoPaymaster = createSmartAccountClient(
          account: account,
          bundler: bundlerOk,
          publicClient: publicOk,
        );

        await expectLater(
          prepareUserOperationForErc20Paymaster(
            smartAccountClient: clientNoPaymaster,
            pimlicoClient: makePimlico(),
            token: token,
            calls: [Call(to: recipient, value: BigInt.one)],
            maxFeePerGas: BigInt.from(1000000000),
            maxPriorityFeePerGas: BigInt.from(100000000),
          ),
          throwsStateError,
        );

        // 2. Dual failure: prepareUserOperationWithAuth + getTokenAllowance both fail.
        final publicFail = createPublicClient(
          url: 'https://rpc.example.com',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            await Future<void>.delayed(const Duration(milliseconds: 4));
            return _rpcError(body['id'], -32000, 'rpc failed');
          }),
        );
        final clientFail = createSmartAccountClient(
          account: account,
          bundler: bundlerOk,
          publicClient: publicFail,
        );

        await expectLater(
          prepareUserOperationForErc20Paymaster(
            smartAccountClient: clientFail,
            pimlicoClient: makePimlico(),
            token: token,
            calls: [Call(to: recipient, value: BigInt.one)],
            maxFeePerGas: BigInt.from(1000000000),
            maxPriorityFeePerGas: BigInt.from(100000000),
          ),
          throwsA(isA<BundlerRpcError>()),
        );

        // 3. Sync-throwing account.getAddress() while quotesFuture fails async.
        final syncFailClient = createSmartAccountClient(
          account: _SyncThrowingAddressAccount(account),
          bundler: bundlerOk,
          publicClient: publicOk,
        );
        await expectLater(
          prepareUserOperationForErc20Paymaster(
            smartAccountClient: syncFailClient,
            pimlicoClient: makePimlico(failQuotes: true),
            token: token,
            calls: [Call(to: recipient, value: BigInt.one)],
            maxFeePerGas: BigInt.from(1000000000),
            maxPriorityFeePerGas: BigInt.from(100000000),
          ),
          throwsA(anyOf(isA<StateError>(), isA<BundlerRpcError>())),
        );
      });
    });

    test(
        'SafeSmartAccount._signWithOwners: preserves ascending signer order '
        'under reversed delays & leaks zero unhandled errors on async/sync '
        'owner failures', () async {
      final rawOwners = [
        PrivateKeyOwner(key1),
        PrivateKeyOwner(key2),
        PrivateKeyOwner(key3),
        PrivateKeyOwner(key4),
      ];
      final webAuthnOk = _DelayedWebAuthnOwner(
        BigInt.from(0x123456),
        BigInt.from(0x789abc),
        Uint8List.fromList([1, 2, 3, 4]),
        const Duration(milliseconds: 12),
      );

      final userOp = UserOperationV07(
        sender: mockAccountAddr,
        nonce: BigInt.zero,
        callData: '0x',
        callGasLimit: BigInt.from(100000),
        verificationGasLimit: BigInt.from(100000),
        preVerificationGas: BigInt.from(21000),
        maxFeePerGas: BigInt.from(1000000000),
        maxPriorityFeePerGas: BigInt.from(100000000),
      );

      // Reference signature with zero delays.
      final refSafe = createSafeSmartAccount(
        owners: [...rawOwners, webAuthnOk],
        chainId: BigInt.one,
        address: mockAccountAddr,
      );
      final refSig = await refSafe.signUserOperation(userOp);

      // Concurrent signature with staggered/reversed delays.
      final delays = [15, 3, 9, 0];
      final delayedSafe = createSafeSmartAccount(
        owners: [
          for (var i = 0; i < rawOwners.length; i++)
            _FaultyAccountOwner(
              rawOwners[i],
              onSign: (hash, inner) async {
                await Future<void>.delayed(Duration(milliseconds: delays[i]));
                return inner.signRawHash(hash);
              },
            ),
          webAuthnOk,
        ],
        chainId: BigInt.one,
        address: mockAccountAddr,
      );
      final delayedSig = await delayedSafe.signUserOperation(userOp);
      expect(delayedSig, equals(refSig));

      await _assertNoUnhandledZoneErrors(() async {
        // 1. Multiple owners fail asynchronously at different times while one succeeds.
        final multiFailSafe = createSafeSmartAccount(
          owners: [
            _FaultyAccountOwner(
              rawOwners[0],
              onSign: (hash, inner) async {
                await Future<void>.delayed(const Duration(milliseconds: 2));
                throw StateError('owner 0 rejected');
              },
            ),
            _FaultyAccountOwner(
              rawOwners[1],
              onSign: (hash, inner) async {
                await Future<void>.delayed(const Duration(milliseconds: 8));
                throw const FormatException('owner 1 failed');
              },
            ),
            rawOwners[2],
          ],
          chainId: BigInt.one,
          address: mockAccountAddr,
        );
        await expectLater(
          multiFailSafe.signUserOperation(userOp),
          throwsA(anyOf(isA<StateError>(), isA<FormatException>())),
        );

        // 2. Regression: earlier owner (0x0000...0001, guaranteed before the
        //    WebAuthn shared signer in ascending signer order) starts an async
        //    Future that rejects AND a later owner throws SYNCHRONOUSLY inside
        //    signP256. Without wrapping each owner in an async helper, the
        //    list literal aborts before Future.wait attaches error handlers.
        final syncAndAsyncFailSafe = createSafeSmartAccount(
          owners: [
            _FaultyAccountOwner(
              rawOwners[0],
              addressOverride: EthereumAddress.fromHex(
                '0x0000000000000000000000000000000000000001',
              ),
              onSign: (hash, inner) async {
                await Future<void>.delayed(const Duration(milliseconds: 5));
                throw StateError('async owner failed after sync throw');
              },
            ),
            _SyncThrowingWebAuthnOwner(
              BigInt.from(0xabcdef),
              BigInt.from(0xfedcba),
              Uint8List.fromList([9, 8, 7]),
            ),
          ],
          chainId: BigInt.one,
          address: mockAccountAddr,
        );
        await expectLater(
          syncAndAsyncFailSafe.signUserOperation(userOp),
          throwsA(anyOf(isA<UnsupportedError>(), isA<StateError>())),
        );
      });
    });

    test(
        'PimlicoClient._chainIdFuture race: concurrent dual error clears '
        'cache cleanly and immediate retry succeeds', () async {
      await _assertNoUnhandledZoneErrors(() async {
        final token = EthereumAddress.fromHex(
          '0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238',
        );
        var chainIdCalls = 0;

        final pimlico = createPimlicoClient(
          url: 'https://pimlico.example.com',
          entryPoint: EntryPointAddresses.v07,
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final method = body['method'] as String;
            if (method == 'eth_chainId') {
              chainIdCalls++;
              await Future<void>.delayed(const Duration(milliseconds: 5));
              if (chainIdCalls == 1) {
                return _rpcError(body['id'], -32000, 'transient chainId error');
              }
              return _rpcResult(body['id'], '0xaa36a7');
            }
            return _rpcResult(body['id'], {
              'quotes': [
                {
                  'token': token.hex,
                  'paymaster': '0x888888888888Ec68A58AB8094Cc1AD20Ba3D2402',
                  'postOpGas': '0x124f8',
                  'exchangeRate': '0xba2c2b15',
                },
              ],
            });
          }),
        );

        // Two concurrent calls share the first failing eth_chainId request.
        // The first caller immediately retries inside its catch handler.
        Future<List<PimlicoTokenQuote>>? immediateRetry;
        final call1 = pimlico.getTokenQuotes([token]).catchError((Object _) {
          immediateRetry = pimlico.getTokenQuotes([token]);
          return <PimlicoTokenQuote>[];
        });
        final call2 = pimlico.getTokenQuotes([token]);

        await call1;
        await expectLater(call2, throwsA(isA<BundlerRpcError>()));
        expect(chainIdCalls, equals(1));

        // Immediate retry + concurrent third call share the single retry RPC.
        final results = await Future.wait([
          immediateRetry!,
          pimlico.getTokenQuotes([token]),
        ]);
        expect(results[0].single.token, equals(token));
        expect(results[1].single.token, equals(token));
        expect(chainIdCalls, equals(2));
      });
    });
  });
}
