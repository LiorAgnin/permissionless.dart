import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:permissionless/permissionless.dart';
import 'package:test/test.dart';

void main() {
  group('PublicClient', () {
    late PublicClient client;
    late List<Map<String, dynamic>> capturedRequests;

    MockClient createMockClient(
      dynamic Function(Map<String, dynamic> request) responseFactory,
    ) {
      capturedRequests = [];
      return MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        capturedRequests.add(body);
        final response = responseFactory(body);
        return http.Response(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': body['id'],
            'result': response,
          }),
          200,
        );
      });
    }

    group('getCode', () {
      test('returns bytecode for deployed contract', () async {
        final mockClient = createMockClient(
          (_) => '0x608060405234801561001057600080fd5b50',
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final code = await client.getCode(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
        );

        expect(code, equals('0x608060405234801561001057600080fd5b50'));
        expect(capturedRequests[0]['method'], equals('eth_getCode'));
        expect(capturedRequests[0]['params'][1], equals('latest'));
      });

      test('returns 0x for EOA', () async {
        final mockClient = createMockClient((_) => '0x');
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final code = await client.getCode(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
        );

        expect(code, equals('0x'));
      });

      test('supports custom block tag', () async {
        final mockClient = createMockClient((_) => '0x');
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        await client.getCode(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
          blockTag: 'pending',
        );

        expect(capturedRequests[0]['params'][1], equals('pending'));
      });
    });

    group('isDeployed', () {
      test('returns true for deployed contract', () async {
        final mockClient = createMockClient(
          (_) => '0x608060405234801561001057600080fd5b50',
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final deployed = await client.isDeployed(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
        );

        expect(deployed, isTrue);
      });

      test('returns false for EOA', () async {
        final mockClient = createMockClient((_) => '0x');
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final deployed = await client.isDeployed(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
        );

        expect(deployed, isFalse);
      });
    });

    group('getBalance', () {
      test('returns balance in wei', () async {
        final mockClient = createMockClient(
          (_) => '0xde0b6b3a7640000', // 1 ETH in wei
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final balance = await client.getBalance(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
        );

        expect(balance, equals(BigInt.parse('1000000000000000000')));
        expect(capturedRequests[0]['method'], equals('eth_getBalance'));
      });

      test('handles zero balance', () async {
        final mockClient = createMockClient((_) => '0x0');
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final balance = await client.getBalance(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
        );

        expect(balance, equals(BigInt.zero));
      });
    });

    group('call', () {
      test('executes call and returns result', () async {
        final mockClient = createMockClient(
          (_) =>
              '0x0000000000000000000000000000000000000000000000000000000000000064',
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final result = await client.call(
          Call(
            to: EthereumAddress.fromHex(
              '0x1234567890123456789012345678901234567890',
            ),
            data: '0x70a08231', // balanceOf selector
          ),
        );

        expect(
          result,
          equals(
            '0x0000000000000000000000000000000000000000000000000000000000000064',
          ),
        );
        expect(capturedRequests[0]['method'], equals('eth_call'));
      });

      test('includes value when non-zero', () async {
        final mockClient = createMockClient((_) => '0x');
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        await client.call(
          Call(
            to: EthereumAddress.fromHex(
              '0x1234567890123456789012345678901234567890',
            ),
            value: BigInt.from(1000000000000000000),
            data: '0x',
          ),
        );

        final params = capturedRequests[0]['params'] as List<dynamic>;
        final callParams = params[0] as Map<String, dynamic>;
        // cast to-hex 1000000000000000000
        expect(callParams['value'], equals('0xde0b6b3a7640000'));
      });

      test('deployless factory call omits to and embeds factory bytecode',
          () async {
        final mockClient = createMockClient(
          (_) =>
              '0x0000000000000000000000000000000000000000000000000000000000000001',
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final to = EthereumAddress.fromHex(
          '0x1234567890123456789012345678901234567890',
        );
        final factory = EthereumAddress.fromHex(
          '0xabcdefabcdefabcdefabcdefabcdefabcdefabcd',
        );

        await client.call(
          Call(to: to, data: '0x9cfd7cff'),
          factory: factory,
          factoryData: '0xdeadbeef',
        );

        expect(capturedRequests[0]['method'], equals('eth_call'));
        final params = capturedRequests[0]['params'] as List<dynamic>;
        final callParams = params[0] as Map<String, dynamic>;
        expect(callParams.containsKey('to'), isFalse);
        final data = callParams['data'] as String;
        // viem deploylessCallViaFactoryBytecode prefix
        expect(
          data.startsWith(
            '0x608060405234801561001057600080fd5b506040516102c03803806102c0',
          ),
          isTrue,
        );
        // factory address appears in ABI-encoded constructor args (no 0x)
        expect(
          data.toLowerCase(),
          contains(
            '000000000000000000000000abcdefabcdefabcdefabcdefabcdefabcdefabcd',
          ),
        );
      });
    });

    group('getTransactionCount', () {
      test('returns nonce', () async {
        final mockClient = createMockClient((_) => '0x5');
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final nonce = await client.getTransactionCount(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
        );

        expect(nonce, equals(BigInt.from(5)));
        expect(
          capturedRequests[0]['method'],
          equals('eth_getTransactionCount'),
        );
      });
    });

    group('getGasPrice', () {
      test('returns gas price in wei', () async {
        final mockClient = createMockClient(
          (_) => '0x3b9aca00', // 1 gwei
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final gasPrice = await client.getGasPrice();

        expect(gasPrice, equals(BigInt.from(1000000000)));
        expect(capturedRequests[0]['method'], equals('eth_gasPrice'));
      });
    });

    group('getMaxPriorityFeePerGas', () {
      test('returns priority fee', () async {
        final mockClient = createMockClient(
          (_) => '0x77359400', // 2 gwei
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final priorityFee = await client.getMaxPriorityFeePerGas();

        expect(priorityFee, equals(BigInt.from(2000000000)));
        expect(
          capturedRequests[0]['method'],
          equals('eth_maxPriorityFeePerGas'),
        );
      });
    });

    group('getChainId', () {
      test('returns chain ID', () async {
        final mockClient = createMockClient((_) => '0x1');
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final chainId = await client.getChainId();

        expect(chainId, equals(BigInt.one));
        expect(capturedRequests[0]['method'], equals('eth_chainId'));
      });
    });

    group('getFeeData', () {
      test('returns gas price and priority fee', () async {
        final mockClient = createMockClient(
          (body) => switch (body['method']) {
            'eth_gasPrice' => '0x3b9aca00', // 1 gwei
            'eth_maxPriorityFeePerGas' => '0x77359400', // 2 gwei
            _ => null,
          },
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final feeData = await client.getFeeData();

        expect(feeData.gasPrice, equals(BigInt.from(1000000000)));
        expect(feeData.maxPriorityFeePerGas, equals(BigInt.from(2000000000)));
      });

      test('runs eth_gasPrice and eth_maxPriorityFeePerGas concurrently',
          () async {
        final gasPriceStarted = Completer<void>();
        final priorityFeeStarted = Completer<void>();
        final release = Completer<void>();

        void checkBothStarted() {
          if (gasPriceStarted.isCompleted &&
              priorityFeeStarted.isCompleted &&
              !release.isCompleted) {
            release.complete();
          }
        }

        final mockClient = MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final method = body['method'] as String;
          if (method == 'eth_gasPrice') {
            gasPriceStarted.complete();
          } else if (method == 'eth_maxPriorityFeePerGas') {
            priorityFeeStarted.complete();
          }
          checkBothStarted();
          await release.future;

          final result = switch (method) {
            'eth_gasPrice' => '0x3b9aca00',
            'eth_maxPriorityFeePerGas' => '0x77359400',
            _ => null,
          };
          return http.Response(
            jsonEncode({'jsonrpc': '2.0', 'id': body['id'], 'result': result}),
            200,
          );
        });
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final feeData = await client.getFeeData();

        expect(release.isCompleted, isTrue);
        expect(feeData.gasPrice, equals(BigInt.from(1000000000)));
        expect(feeData.maxPriorityFeePerGas, equals(BigInt.from(2000000000)));
      });

      test('returns null priority fee when EIP-1559 RPC returns an error',
          () async {
        final mockClient = MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final method = body['method'] as String;
          if (method == 'eth_maxPriorityFeePerGas') {
            return http.Response(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': body['id'],
                'error': {'code': -32601, 'message': 'Method not found'},
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': '0x3b9aca00',
            }),
            200,
          );
        });
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final feeData = await client.getFeeData();

        expect(feeData.gasPrice, equals(BigInt.from(1000000000)));
        expect(feeData.maxPriorityFeePerGas, isNull);
      });

      test('propagates non-Exception errors from eth_maxPriorityFeePerGas',
          () async {
        final mockClient = MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final method = body['method'] as String;
          if (method == 'eth_maxPriorityFeePerGas') {
            throw StateError('unexpected failure');
          }
          return http.Response(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': '0x3b9aca00',
            }),
            200,
          );
        });
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        await expectLater(client.getFeeData(), throwsStateError);
      });
    });

    group('getAccountNonce', () {
      test('returns ERC-4337 nonce from EntryPoint', () async {
        final mockClient = createMockClient(
          (_) =>
              '0x0000000000000000000000000000000000000000000000000000000000000003',
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final nonce = await client.getAccountNonce(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
          EntryPointAddresses.v07,
        );

        expect(nonce, equals(BigInt.from(3)));
        expect(capturedRequests[0]['method'], equals('eth_call'));

        // Verify call is to EntryPoint
        final params = capturedRequests[0]['params'] as List<dynamic>;
        final callParams = params[0] as Map<String, dynamic>;
        expect(callParams['to'], equals(EntryPointAddresses.v07.hex));

        // cast calldata "getNonce(address,uint192)" \
        //   0x1234567890123456789012345678901234567890 0
        expect(
          callParams['data'],
          equals(
            '0x35567e1a'
            '0000000000000000000000001234567890123456789012345678901234567890'
            '0000000000000000000000000000000000000000000000000000000000000000',
          ),
        );
      });

      test('supports custom nonce key', () async {
        final mockClient = createMockClient(
          (_) =>
              '0x0000000000000000000000000000000000000000000000000000000000000001',
        );
        client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        final nonce = await client.getAccountNonce(
          EthereumAddress.fromHex('0x1234567890123456789012345678901234567890'),
          EntryPointAddresses.v07,
          nonceKey: BigInt.from(1),
        );

        expect(nonce, equals(BigInt.one));

        final params = capturedRequests[0]['params'] as List<dynamic>;
        final callParams = params[0] as Map<String, dynamic>;
        // cast calldata "getNonce(address,uint192)" \
        //   0x1234567890123456789012345678901234567890 1
        expect(
          callParams['data'],
          equals(
            '0x35567e1a'
            '0000000000000000000000001234567890123456789012345678901234567890'
            '0000000000000000000000000000000000000000000000000000000000000001',
          ),
        );
      });
    });

    group('getSenderAddress', () {
      test('returns address from helper-bytecode eth_call result', () async {
        // Helper returns ABI-encoded address as normal eth_call data
        final mockClient = MockClient(
          (request) async => http.Response(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': 1,
              'result':
                  '0x000000000000000000000000d8da6bf26964af9d7eed9e03e53415d37aa96045',
            }),
            200,
          ),
        );
        final client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        const initCode = '0x5de4839a76cf55d0c90e2061ef4386d962E15ae3'
            '5fbfb9cf0000000000000000000000000000000000000000000000000000000000000001';

        final address = await client.getSenderAddress(
          initCode: initCode,
          entryPoint: EntryPointAddresses.v07,
        );

        expect(
          address.hex.toLowerCase(),
          equals('0xd8da6bf26964af9d7eed9e03e53415d37aa96045'),
        );
      });

      test('throws PublicRpcError when helper returns empty data', () async {
        final mockClient = MockClient(
          (request) async => http.Response(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': 1,
              'result': '0x',
            }),
            200,
          ),
        );
        final client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        expect(
          () => client.getSenderAddress(
            initCode: '0x1234',
            entryPoint: EntryPointAddresses.v07,
          ),
          throwsA(isA<PublicRpcError>()),
        );
      });

      test('uses eth_call with no to and deploy bytecode + constructor args',
          () async {
        String? capturedData;
        Map<String, dynamic>? capturedTx;
        final mockClient = MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['method'], equals('eth_call'));
          final params = body['params'] as List<dynamic>;
          capturedTx = params[0] as Map<String, dynamic>;
          capturedData = capturedTx!['data'] as String;
          return http.Response(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': 1,
              'result':
                  '0x0000000000000000000000001234567890123456789012345678901234567890',
            }),
            200,
          );
        });
        final client = createPublicClient(
          url: 'http://localhost:8545',
          httpClient: mockClient,
        );

        await client.getSenderAddress(
          initCode: '0xaabbccdd',
          entryPoint: EntryPointAddresses.v07,
        );

        // No `to` — creation bytecode path
        expect(capturedTx!.containsKey('to'), isFalse);
        // Starts with GetSenderAddressHelper bytecode
        expect(capturedData!.startsWith('0x6080604052'), isTrue);
        // Constructor args appended after bytecode; entryPoint address in head
        expect(
          capturedData!.toLowerCase().contains(
                EntryPointAddresses.v07.hex.substring(2).toLowerCase(),
              ),
          isTrue,
        );
        // initCode bytes present in tail
        expect(capturedData!.contains('aabbccdd'), isTrue);
      });
    });
  });
}
