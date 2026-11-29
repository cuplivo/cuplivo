import 'dart:typed_data';

import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('an offset view yields exactly its own bytes', () {
    // A desktop asset bundle hands back a view into a larger buffer. Taking
    // `buffer.asUint8List()` ignored that offset, so the interpreter received
    // misaligned wasm and every plugin crashed on first render — while tests
    // that read the file directly passed.
    final backing = Uint8List.fromList([0xDE, 0xAD, 1, 2, 3, 4, 0xBE, 0xEF]);
    final view = ByteData.view(backing.buffer, 2, 4);

    expect(PluginProvider.assetBytes(view), [1, 2, 3, 4]);
  });

  test('a view covering the whole buffer is returned unchanged', () {
    final backing = Uint8List.fromList([0, 97, 115, 109]); // \0asm
    expect(PluginProvider.assetBytes(ByteData.sublistView(backing)), [
      0,
      97,
      115,
      109,
    ]);
  });
}
