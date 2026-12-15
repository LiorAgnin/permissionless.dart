import 'dart:convert';
import 'dart:typed_data';

import 'package:web3dart/web3dart.dart' show keccak256;

/// Computes the Ethereum Keccak-256 hash of [input].
Uint8List fastKeccak256(Uint8List input) => keccak256(input);

/// Computes the Ethereum Keccak-256 hash of the UTF-8 encoding of [input].
Uint8List fastKeccak256Utf8(String input) => keccak256(utf8.encode(input));
