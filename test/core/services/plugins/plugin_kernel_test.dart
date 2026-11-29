import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// The kernel is a 588 KB generated binary that every plugin runs through.
/// Its hash lives in `tool/lua-plugin-runtime/README.md`; this test is what makes
/// that file more than a comment — a rebuilt kernel has to be acknowledged here
/// and in the build recipe together.
void main() {
  test('the shipped kernel is the one the build recipe names', () {
    final file = File('assets/plugins/lua.wasm');
    expect(file.existsSync(), isTrue, reason: 'the kernel asset is missing');

    final bytes = file.readAsBytesSync();
    expect(bytes.length, 588480);

    final digest = sha256.convert(bytes).toString();
    expect(
      digest,
      '857fbeea4a3e71368043fc0ca81c96a29d3110f062a2ac35029ffff179b00f3a',
    );

    // A wasm module starts with the magic and version a decoder will demand.
    expect(bytes.sublist(0, 4), [0x00, 0x61, 0x73, 0x6d]);
  });
}
