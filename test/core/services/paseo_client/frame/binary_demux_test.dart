import 'dart:convert';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/frame/binary_demux.dart';
import 'package:Cuplivo/core/services/paseo_client/frame/frame_transport.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _leb(int value) => encodeLeb128Uint(value);

Uint8List _diffBeginBytes() {
  final b = BytesBuilder(copy: false);
  b.addByte(DiffOpcode.begin);
  b.addByte(3); // slot
  b.addByte(1); // version
  b.add(_leb(7)); // revision
  b.add(_leb(5)); // baseRevision
  void str(String s) {
    final e = utf8.encode(s);
    b.add(_leb(e.length));
    b.add(e);
  }

  str('base');
  str('head');
  str('merge');
  b.add(_leb(1)); // entry count
  str('lib/a.dart'); // path
  str(''); // oldPath (empty -> null)
  b.addByte(1); // modified
  b.addByte(0); // text
  b.add(_leb(12)); // additions
  b.add(_leb(3)); // deletions
  b.addByte(1); // body
  return b.takeBytes();
}

Uint8List _diffBodiesBytes() {
  final b = BytesBuilder(copy: false);
  b.addByte(DiffOpcode.bodies);
  b.addByte(3);
  b.addByte(1);
  b.add(_leb(7));
  void str(String s) {
    final e = utf8.encode(s);
    b.add(_leb(e.length));
    b.add(e);
  }

  b.add(_leb(1)); // file count
  str('lib/a.dart');
  b.add(_leb(1)); // hunks
  b.add(_leb(1)); // oldStart
  b.add(_leb(2)); // oldCount
  b.add(_leb(10)); // newStart
  b.add(_leb(3)); // newCount
  b.add(_leb(2)); // lines
  // line 1: header, no runs
  b.addByte(3); // kind header(3), no runs flag
  str('@@ -1,2 +10,3 @@');
  b.add(_leb(0));
  // line 2: add with runs: run(style keyword=1, len 3) + run(null=0, len 2)
  b.addByte(128 | 1); // runs flag | add(1)
  str('abcde');
  b.add(_leb(2));
  b.addByte(1);
  b.add(_leb(3));
  b.addByte(0);
  b.add(_leb(2));
  return b.takeBytes();
}

void main() {
  group('terminal frames', () {
    test('round-trip through encode/decode', () {
      final wire = encodeTerminalFrame(
        opcode: TerminalOpcode.output,
        slot: 7,
        payload: Uint8List.fromList('echo'.codeUnits),
      );
      final frame = decodeBinaryFrame(wire);
      expect(frame, isA<TerminalFrame>());
      final t = frame as TerminalFrame;
      expect(t.opcode, TerminalOpcode.output);
      expect(t.slot, 7);
      expect(t.payload, Uint8List.fromList('echo'.codeUnits));
    });

    test('short frame returns null', () {
      expect(decodeBinaryFrame(Uint8List.fromList([0x01])), isNull);
    });
  });

  group('file transfer frames', () {
    const metadata = FileBeginMetadata(
      mime: 'text/plain',
      size: 4,
      encoding: 'utf-8',
      modifiedAt: '2026-01-01T00:00:00Z',
      fileName: 'a.txt',
    );

    test('begin/chunk/end round-trip', () {
      final begin = decodeBinaryFrame(
        encodeFileBeginFrame(requestId: 'req-1', metadata: metadata),
      );
      expect(begin, isA<FileBeginFrame>());
      final b = begin as FileBeginFrame;
      expect(b.requestId, 'req-1');
      expect(b.metadata.mime, 'text/plain');
      expect(b.metadata.size, 4);
      expect(b.metadata.fileName, 'a.txt');

      final chunk =
          decodeBinaryFrame(
                encodeFileChunkFrame(
                  requestId: 'req-1',
                  payload: Uint8List.fromList([1, 2, 3, 4]),
                ),
              )
              as FileChunkFrame;
      expect(chunk.payload, Uint8List.fromList([1, 2, 3, 4]));

      final end =
          decodeBinaryFrame(encodeFileEndFrame(requestId: 'req-1'))
              as FileEndFrame;
      expect(end.requestId, 'req-1');
    });

    test('malformed begin (truncated metadata) returns null', () {
      final ids = utf8.encode('r');
      final wire = Uint8List.fromList([
        FileOpcode.fileBegin,
        ids.length,
        ...ids,
        0,
        5,
        65,
      ]);
      expect(decodeBinaryFrame(wire), isNull);
    });

    test('file-end with a body returns null', () {
      final wire = encodeFileEndFrame(requestId: 'r');
      final withBody = Uint8List.fromList([...wire, 9]);
      expect(decodeBinaryFrame(withBody), isNull);
    });
  });

  group('plugin frames', () {
    test('event and output round-trip', () {
      final ev =
          decodeBinaryFrame(
                encodePluginEventFrame('sub-1', Uint8List.fromList([9])),
              )
              as PluginEventFrame;
      expect(ev.subscriptionId, 'sub-1');
      expect(ev.payload, Uint8List.fromList([9]));

      final out =
          decodeBinaryFrame(
                encodePluginOutputFrame('req-9', Uint8List.fromList([1, 2])),
              )
              as PluginOutputFrame;
      expect(out.requestId, 'req-9');
      expect(out.payload, Uint8List.fromList([1, 2]));
    });

    test('input round-trip carries pluginId/method json header', () {
      final frame =
          decodeBinaryFrame(
                encodePluginInputFrame(
                  requestId: 'req-2',
                  pluginId: 'p1',
                  method: 'doThing',
                  payload: Uint8List.fromList([5]),
                ),
              )
              as PluginInputFrame;
      expect(frame.pluginId, 'p1');
      expect(frame.method, 'doThing');
      expect(frame.payload, Uint8List.fromList([5]));
    });
  });

  group('host route frames', () {
    test('route id + payload preserved, enclosed frame untouched', () {
      final id = utf8.encode('route-1');
      final inner = encodeTerminalFrame(
        opcode: TerminalOpcode.input,
        slot: 2,
        payload: Uint8List.fromList('x'.codeUnits),
      );
      final wire = Uint8List(3 + id.length + inner.length);
      wire[0] = hostRouteOpcode;
      wire[1] = (id.length >> 8) & 0xff;
      wire[2] = id.length & 0xff;
      wire.setRange(3, 3 + id.length, id);
      wire.setRange(3 + id.length, wire.length, inner);

      final frame = decodeBinaryFrame(wire) as HostRouteFrame;
      expect(frame.routeId, 'route-1');
      expect(frame.payload, inner);
    });

    test('zero-length route id returns null', () {
      expect(decodeBinaryFrame(Uint8List.fromList([0x30, 0, 0])), isNull);
    });
  });

  group('diff frames', () {
    test('begin decodes entries', () {
      final frame = decodeBinaryFrame(_diffBeginBytes()) as DiffBeginFrame;
      expect(frame.slot, 3);
      expect(frame.revision, 7);
      expect(frame.baseRevision, 5);
      expect(frame.baseSha, 'base');
      final e = frame.entries.single;
      expect(e.path, 'lib/a.dart');
      expect(e.oldPath, isNull);
      expect(e.change, 'modified');
      expect(e.content, 'text');
      expect(e.additions, 12);
      expect(e.body, isTrue);
    });

    test('bodies decode hunks, lines and runs', () {
      final frame = decodeBinaryFrame(_diffBodiesBytes()) as DiffBodiesFrame;
      final file = frame.files.single;
      expect(file.path, 'lib/a.dart');
      final hunk = file.hunks.single;
      expect(hunk.oldStart, 1);
      expect(hunk.newStart, 10);
      expect(hunk.lines, hasLength(2));
      expect(hunk.lines[0].kind, 'header');
      expect(hunk.lines[0].runs, isNull);
      final added = hunk.lines[1];
      expect(added.kind, 'add');
      expect(added.content, 'abcde');
      expect(added.runs, hasLength(2));
      expect(added.runs![0].style, 'keyword');
      expect(added.runs![0].length, 3);
      expect(added.runs![1].style, isNull);
      expect(added.runs![1].length, 2);
    });

    test('end decodes flags, omitted and error', () {
      final b = BytesBuilder(copy: false);
      b.addByte(DiffOpcode.end);
      b.addByte(4);
      b.addByte(1);
      b.add(_leb(9));
      b.addByte(1); // diffTooLarge
      b.add(_leb(1));
      final omitted = utf8.encode('big.bin');
      b.add(_leb(omitted.length));
      b.add(omitted);
      b.addByte(1); // NOT_GIT_REPO
      final message = utf8.encode('no repo');
      b.add(_leb(message.length));
      b.add(message);

      final frame = decodeBinaryFrame(b.takeBytes()) as DiffEndFrame;
      expect(frame.diffTooLarge, isTrue);
      expect(frame.omitted, ['big.bin']);
      expect(frame.errorCode, 'NOT_GIT_REPO');
      expect(frame.errorMessage, 'no repo');
    });

    test('malformed diff throws (unknown version)', () {
      final b = BytesBuilder(copy: false);
      b.addByte(DiffOpcode.begin);
      b.addByte(1);
      b.addByte(2); // version != 1
      b.add(_leb(0));
      expect(
        () => decodeBinaryFrame(b.takeBytes()),
        throwsA(isA<InvalidDiffFrameError>()),
      );
    });

    test('truncated diff throws', () {
      final full = _diffBeginBytes();
      final cut = Uint8List.sublistView(full, 0, full.length - 2);
      expect(
        () => decodeBinaryFrame(cut),
        throwsA(isA<InvalidDiffFrameError>()),
      );
    });
  });

  group('unknown opcodes', () {
    test('unknown byte returns null (faithful skip)', () {
      expect(decodeBinaryFrame(Uint8List.fromList([0x77, 1, 2])), isNull);
      expect(decodeBinaryFrame(Uint8List.fromList([0x00, 1])), isNull);
      expect(decodeBinaryFrame(Uint8List(0)), isNull);
    });
  });

  group('frame transport envelopes', () {
    test('passthrough text and binary frames', () {
      final a = FrameTransportAssembler()..enabled = true;
      expect(a.feed('hello'), isA<TextTransportFrame>());
      final bin = a.feed(Uint8List.fromList([1, 2, 3])) as BinaryTransportFrame;
      expect(bin.data, Uint8List.fromList([1, 2, 3]));
    });

    test('chunked binary message reassembles across chunks', () {
      final a = FrameTransportAssembler()..enabled = true;
      final payload = Uint8List.fromList(List<int>.generate(30, (i) => i));
      final chunks = chunkTransportFrame(
        payload,
        isText: false,
        frameBytes: 12,
      );
      expect(chunks, isNotEmpty);
      TransportFrame? delivered;
      for (final c in chunks) {
        delivered = a.feed(c) ?? delivered;
      }
      final bin = delivered as BinaryTransportFrame;
      expect(bin.data, payload);
    });

    test('small payload needs no envelope', () {
      expect(
        chunkTransportFrame(
          Uint8List.fromList([1]),
          isText: false,
          frameBytes: 64,
        ),
        isEmpty,
      );
    });

    test('single-shot envelope accepted once enabled', () {
      final a = FrameTransportAssembler()..enabled = true;
      final wire = encodeSingleFrameEnvelope(
        Uint8List.fromList('hi'.codeUnits),
        isText: true,
        encoded: false,
      );
      final delivered = a.feed(wire) as TextTransportFrame;
      expect(delivered.text, 'hi');
    });

    test('single-shot envelope while disabled is rejected', () {
      final a = FrameTransportAssembler();
      final wire = encodeSingleFrameEnvelope(
        Uint8List.fromList('hi'.codeUnits),
        isText: true,
        encoded: false,
      );
      expect(() => a.feed(wire), throwsA(isA<FrameTransportProtocolError>()));
    });

    test('multi-chunk while disabled is rejected', () {
      final a = FrameTransportAssembler();
      final chunk = Uint8List.fromList(<int>[
        frameTransportOpcode,
        1,
        frameKindBinary,
        frameFlagStart,
        1,
      ]);
      expect(() => a.feed(chunk), throwsA(isA<FrameTransportProtocolError>()));
    });

    test('encoded frame without codec fails closed', () {
      final a = FrameTransportAssembler()..enabled = true;
      final wire = encodeSingleFrameEnvelope(
        Uint8List.fromList([1, 2]),
        isText: false,
        encoded: true,
      );
      expect(() => a.feed(wire), throwsA(isA<FrameTransportProtocolError>()));
    });

    test('bad version rejected', () {
      final a = FrameTransportAssembler()..enabled = true;
      final wire = Uint8List.fromList(<int>[
        frameTransportOpcode,
        9,
        frameKindBinary,
        frameFlagStart | frameFlagEnd,
        1,
      ]);
      expect(() => a.feed(wire), throwsA(isA<FrameTransportProtocolError>()));
    });

    test('assembled text decodes utf8', () {
      final a = FrameTransportAssembler()..enabled = true;
      final payload = utf8.encode('héllo wörld — chunked');
      final chunks = chunkTransportFrame(payload, isText: true, frameBytes: 10);
      TransportFrame? delivered;
      for (final c in chunks) {
        delivered = a.feed(c) ?? delivered;
      }
      expect((delivered as TextTransportFrame).text, 'héllo wörld — chunked');
    });
  });
}
