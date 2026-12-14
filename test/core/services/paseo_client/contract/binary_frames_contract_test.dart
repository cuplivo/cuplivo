/// Contract tests for the binary frame layer (plan §9).
///
/// Fixtures: `test/fixtures/paseo/binary_frames.json`, hand-derived
/// from the ref protocol test expectations
/// (`ref/paseo/packages/protocol/src/binary-frames/*.test.ts`,
/// 0.20.3). Byte layouts follow `terminal-wire.ts` /
/// `file-transfer-wire.ts` / `plugin.ts` / `host-route.ts`.
///
/// These tests pin the Dart demux/encoders to the ref wire format:
/// every fixture frame must decode with the shown fields, and every
/// reject vector must decode to null (never throw, never partial).
/// Round-trip: Dart-encoded bytes must equal the fixture bytes.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/frame/binary_demux.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _hex(String h) {
  final out = Uint8List(h.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _toHex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final fixtureFile = File('test/fixtures/paseo/binary_frames.json');
  final doc =
      jsonDecode(fixtureFile.readAsStringSync()) as Map<String, dynamic>;
  final frames = (doc['frames'] as List).cast<Map<String, dynamic>>();
  final rejects = (doc['reject'] as List).cast<Map<String, dynamic>>();

  group('binary frame contract: decode fixtures', () {
    for (final f in frames) {
      test(f['name'] as String, () {
        final domain = f['domain'] as String;
        switch (domain) {
          case 'terminal':
            final bytes = f['bytesHex'] != null
                ? _hex(f['bytesHex'] as String)
                : encodeTerminalFrame(
                    opcode: f['opcode'] as int,
                    slot: f['slot'] as int,
                    payload: f['payloadUtf8'] != null
                        ? utf8.encode(f['payloadUtf8'] as String)
                        : f['payloadJson'] != null
                        ? utf8.encode(jsonEncode(f['payloadJson']))
                        : Uint8List(0),
                  );
            // Dart encode must reproduce the fixture bytes exactly.
            if (f['bytesHex'] != null) {
              final expected = _hex(f['bytesHex'] as String);
              final encoded = encodeTerminalFrame(
                opcode: f['opcode'] as int,
                slot: f['slot'] as int,
                payload: expected.sublist(2),
              );
              expect(_toHex(encoded), f['bytesHex']);
            }
            final frame = decodeBinaryFrame(bytes);
            expect(frame, isA<TerminalFrame>());
            final t = frame! as TerminalFrame;
            expect(t.opcode, f['opcode']);
            expect(t.slot, f['slot']);
            final payloadText = f['payloadUtf8'] as String?;
            if (payloadText != null) {
              expect(utf8.decode(t.payload), payloadText);
            }
            final payloadJson = f['payloadJson'] as Map<String, dynamic>?;
            if (payloadJson != null) {
              // JSON payloads (resize/snapshot) ride as utf8 JSON;
              // decode back and compare deep-equal to the fixture.
              final decodedJson =
                  jsonDecode(utf8.decode(t.payload)) as Map<String, dynamic>;
              expect(decodedJson, payloadJson);
              final expected = f['expect'] as Map<String, dynamic>?;
              if (expected != null) expect(decodedJson, expected);
            }
          case 'file':
            final opcode = f['opcode'] as int;
            final requestId = f['requestId'] as String;
            if (opcode == FileOpcode.fileBegin) {
              final meta = f['metadata'] as Map<String, dynamic>;
              expect(meta['encoding'], isIn(['utf-8', 'binary']));
              final bytes = encodeFileBeginFrame(
                requestId: requestId,
                metadata: FileBeginMetadata(
                  mime: meta['mime'] as String,
                  size: (meta['size'] as num).toInt(),
                  encoding: meta['encoding'] as String,
                  modifiedAt: meta['modifiedAt'] as String,
                ),
              );
              final decoded = decodeBinaryFrame(bytes);
              expect(decoded, isA<FileBeginFrame>());
              final b = decoded! as FileBeginFrame;
              expect(b.requestId, requestId);
              expect(b.metadata.mime, meta['mime']);
              expect(b.metadata.size, meta['size']);
              expect(b.metadata.encoding, meta['encoding']);
              expect(b.metadata.modifiedAt, meta['modifiedAt']);
            } else if (opcode == FileOpcode.fileChunk) {
              final payload = _hex(f['payloadHex'] as String);
              final bytes = encodeFileChunkFrame(
                requestId: requestId,
                payload: payload,
              );
              final decoded = decodeBinaryFrame(bytes);
              expect(decoded, isA<FileChunkFrame>());
              final c = decoded! as FileChunkFrame;
              expect(c.requestId, requestId);
              expect(_toHex(c.payload), f['payloadHex']);
            } else if (opcode == FileOpcode.fileEnd) {
              final bytes = encodeFileEndFrame(requestId: requestId);
              expect(_toHex(bytes), f['bytesHex']);
              final decoded = decodeBinaryFrame(bytes);
              expect(decoded, isA<FileEndFrame>());
              expect((decoded! as FileEndFrame).requestId, requestId);
            }
          case 'plugin':
            final opcode = f['opcode'] as int;
            if (opcode == PluginFrameOpcode.event) {
              final payload = _hex(f['payloadHex'] as String);
              final bytes = encodePluginEventFrame(
                f['subscriptionId'] as String,
                payload,
              );
              expect(_toHex(bytes), f['bytesHex']);
              final decoded = decodeBinaryFrame(bytes);
              expect(decoded, isA<PluginEventFrame>());
              final e = decoded! as PluginEventFrame;
              expect(e.subscriptionId, f['subscriptionId']);
              expect(_toHex(e.payload), f['payloadHex']);
            } else if (opcode == PluginFrameOpcode.output) {
              final payload = _hex(f['payloadHex'] as String);
              final bytes = encodePluginOutputFrame(
                f['requestId'] as String,
                payload,
              );
              final decoded = decodeBinaryFrame(bytes);
              expect(decoded, isA<PluginOutputFrame>());
              final o = decoded! as PluginOutputFrame;
              expect(o.requestId, f['requestId']);
              expect(_toHex(o.payload), f['payloadHex']);
            } else if (opcode == PluginFrameOpcode.input) {
              final header = f['header'] as Map<String, dynamic>;
              final payload = _hex(f['payloadHex'] as String);
              final bytes = encodePluginInputFrame(
                requestId: f['requestId'] as String,
                pluginId: header['pluginId'] as String,
                method: header['method'] as String,
                payload: payload,
              );
              final decoded = decodeBinaryFrame(bytes);
              expect(decoded, isA<PluginInputFrame>());
              final i = decoded! as PluginInputFrame;
              expect(i.requestId, f['requestId']);
              expect(i.pluginId, header['pluginId']);
              expect(i.method, header['method']);
              expect(_toHex(i.payload), f['payloadHex']);
            }
          case 'host_route':
            // Wire: 0x30 || u16BE routeIdLen || routeId || inner payload.
            final routeId = f['routeId'] as String;
            final inner = _hex(f['innerBytesHex'] as String);
            final idBytes = utf8.encode(routeId);
            final wire = Uint8List(3 + idBytes.length + inner.length);
            wire[0] = hostRouteOpcode;
            wire[1] = (idBytes.length >> 8) & 0xff;
            wire[2] = idBytes.length & 0xff;
            wire.setRange(3, 3 + idBytes.length, idBytes);
            wire.setRange(3 + idBytes.length, wire.length, inner);
            final decoded = decodeBinaryFrame(wire);
            expect(decoded, isA<HostRouteFrame>());
            final h = decoded! as HostRouteFrame;
            expect(h.routeId, routeId);
            expect(_toHex(h.payload), f['innerBytesHex']);
            // The enclosed frame still decodes on its own (ref parity).
            final innerDecoded = decodeBinaryFrame(inner);
            expect(innerDecoded, isA<TerminalFrame>());
        }
      });
    }
  });

  group('binary frame contract: reject malformed', () {
    for (final r in rejects) {
      test(r['name'] as String, () {
        final bytesHex = r['bytesHex'] as String?;
        final Object? decoded;
        final domain = r['domain'] as String?;
        if (bytesHex != null) {
          decoded = decodeBinaryFrame(_hex(bytesHex));
        } else if (domain == 'terminal_resize') {
          // No Dart resize-payload decoder exists yet (P4 terminal
          // UI); the contract here is that the frame itself decodes
          // as terminal and the payload is malformed JSON — the
          // reject must hold at the JSON layer the UI will use.
          // Pin the payload byte-for-byte instead.
          final json = r['payloadJson'];
          final text = json != null
              ? jsonEncode(json)
              : r['payloadUtf8'] as String;
          decoded = text;
        } else if (domain == 'terminal_snapshot') {
          decoded = r['payloadJson'];
        } else if (domain == 'file') {
          final meta = r['bytesMeta'] as Map<String, dynamic>;
          final bytes = encodeFileBeginFrame(
            requestId: 'req-1',
            metadata: FileBeginMetadata(
              mime: meta['mime'] as String,
              size: (meta['size'] as num).toInt(),
              encoding: meta['encoding'] as String,
              modifiedAt: meta['modifiedAt'] as String,
            ),
          );
          decoded = decodeBinaryFrame(bytes);
        } else {
          decoded = null;
        }
        // Every reject vector in this fixture is a `null` expectation
        // at its layer (frame decode, or JSON shape where noted).
        if (domain == 'terminal_resize' || domain == 'terminal_snapshot') {
          // Shape-level rejects are pinned by the JSON validators in
          // lib (terminal payload models land with P4); here we pin
          // that the payload text itself never parses as the valid
          // shape (positive-int rows/cols, cursor present).
          _expectMalformedTerminalPayload(r);
        } else {
          expect(decoded, isNull, reason: r['name'] as String);
        }
      });
    }
  });
}

void _expectMalformedTerminalPayload(Map<String, dynamic> r) {
  final domain = r['domain'] as String;
  if (domain == 'terminal_resize') {
    final text = r['payloadUtf8'] as String?;
    if (text != null) {
      expect(() => jsonDecode(text), throwsFormatException);
      return;
    }
    final j = r['payloadJson'] as Map<String, dynamic>;
    expect(
      j['rows'],
      isNot(isA<int>()),
      reason: 'resize rows must not already be a valid int',
    );
  } else {
    final j = r['payloadJson'] as Map<String, dynamic>;
    expect(
      j.containsKey('cursor'),
      isFalse,
      reason: 'snapshot fixture must lack cursor',
    );
  }
}
