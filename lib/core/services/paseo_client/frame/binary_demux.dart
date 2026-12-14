/// Binary opcode demux (pure Dart).
///
/// Port of `ref/paseo/packages/protocol/src/binary-frames/demux.ts`
/// (0.20.3): one wire byte routes a frame into its domain. Domains:
///
/// * terminal `0x01–0x08` (`terminal-wire.ts`)
/// * file transfer `0x10–0x12` (`file-transfer-wire.ts`)
/// * plugin `0x20–0x22` (`plugin.ts`)
/// * host route `0x30` (`host-route.ts`) — **recognised, not decoded
///   beyond routing**: plan §3.6 forbids exposing `hosts.route.*`, so the
///   demux hands the raw payload to the host-route callback instead of
///   unwrapping the enclosed frame.
/// * diff `0x40–0x42` (`diff.ts`) — LEB128 bodies with highlight runs;
///   decoded structurally, tokens left to the renderer (P5).
///
/// Unknown opcodes and malformed frames of a known domain return null —
/// the reference `decodeBinaryFrame` contract — so callers skip them
/// faithfully instead of dying. The one exception: a *known domain*
/// frame that claims a malformed body also returns null (the reference
/// decoders return null rather than throwing for terminal/file/plugin;
/// diff *throws* `InvalidDiffFrameError`, mirrored here as
/// [InvalidDiffFrameError] so the caller can decide).
library;

import 'dart:convert';
import 'dart:typed_data';

// ---------------------------------------------------------------------------
// Opcodes
// ---------------------------------------------------------------------------

/// Terminal stream opcodes (`TerminalStreamOpcode`, terminal-wire.ts).
abstract final class TerminalOpcode {
  static const int output = 0x01;
  static const int input = 0x02;
  static const int resize = 0x03;
  static const int snapshot = 0x04;
  static const int restore = 0x05;
  static const int replayBegin = 0x06;
  static const int replayData = 0x07;
  static const int replayEnd = 0x08;

  static bool isTerminal(int opcode) => opcode >= output && opcode <= replayEnd;
}

/// File transfer opcodes (`FileTransferOpcode`, file-transfer-wire.ts).
abstract final class FileOpcode {
  static const int fileBegin = 0x10;
  static const int fileChunk = 0x11;
  static const int fileEnd = 0x12;

  static bool isFile(int opcode) => opcode >= fileBegin && opcode <= fileEnd;
}

/// Plugin frame opcodes (`PluginFrameOpcode`, plugin.ts).
abstract final class PluginFrameOpcode {
  static const int event = 0x20;
  static const int output = 0x21;
  static const int input = 0x22;

  static bool isPlugin(int opcode) => opcode >= event && opcode <= input;
}

/// Host-route opcode (`HOST_ROUTE_OPCODE`, host-route.ts).
const int hostRouteOpcode = 0x30;

/// Maximum routed payload bytes (`MAX_ROUTED_PAYLOAD_BYTES`):
/// `MAX_WEBSOCKET_MESSAGE_BYTES - MAX_HOST_ROUTE_HEADER_BYTES` (3 + 256).
const int maxHostRouteHeaderBytes = 3 + 256;
const int maxRoutedPayloadBytes =
    maxWebSocketMessageBytesForDemux - maxHostRouteHeaderBytes;

/// The demux needs the 32 MiB ceiling without importing frame_transport
/// (kept local so the constant appears once, in frame_transport.dart —
/// this alias documents the shared value).
const int maxWebSocketMessageBytesForDemux = 32 * 1024 * 1024;

/// Diff opcodes (`DiffOpcode`, diff.ts; 0x40–0x4f reserved).
abstract final class DiffOpcode {
  static const int begin = 0x40;
  static const int bodies = 0x41;
  static const int end = 0x42;
}

// ---------------------------------------------------------------------------
// Frame types
// ---------------------------------------------------------------------------

/// Decoded binary frame, by domain (mirrors `BinaryFrame` in demux.ts).
sealed class BinaryFrame {
  const BinaryFrame();
}

/// Terminal stream frame: `[opcode][slot u8][payload…]`.
final class TerminalFrame extends BinaryFrame {
  const TerminalFrame({
    required this.opcode,
    required this.slot,
    required this.payload,
  });
  final int opcode;
  final int slot;
  final Uint8List payload;
}

/// `FileBegin` metadata (file-transfer-wire.ts `FileBeginMetadata`).
class FileBeginMetadata {
  const FileBeginMetadata({
    required this.mime,
    required this.size,
    required this.encoding,
    required this.modifiedAt,
    this.revision,
    this.fileName,
  });
  final String mime;
  final int size;

  /// Wire enum: `utf-8 | binary` (validated on decode).
  final String encoding;
  final String modifiedAt;
  final String? revision;
  final String? fileName;
}

/// File transfer frames (`FileBegin` / `FileChunk` / `FileEnd`).
sealed class FileTransferFrame extends BinaryFrame {
  const FileTransferFrame();
}

/// `[0x10][requestId len][requestId][metadata len u16 BE][metadata JSON]`.
final class FileBeginFrame extends FileTransferFrame {
  const FileBeginFrame({required this.requestId, required this.metadata});
  final String requestId;
  final FileBeginMetadata metadata;
}

/// `[0x11][requestId len][requestId][payload…]`.
final class FileChunkFrame extends FileTransferFrame {
  const FileChunkFrame({required this.requestId, required this.payload});
  final String requestId;
  final Uint8List payload;
}

/// `[0x12][requestId len][requestId]` (no body).
final class FileEndFrame extends FileTransferFrame {
  const FileEndFrame({required this.requestId});
  final String requestId;
}

/// Plugin frames (`PluginFrame`).
sealed class PluginFrame extends BinaryFrame {
  const PluginFrame();
}

/// `[0x20][id len][subscriptionId][payload…]`.
final class PluginEventFrame extends PluginFrame {
  const PluginEventFrame({required this.subscriptionId, required this.payload});
  final String subscriptionId;
  final Uint8List payload;
}

/// `[0x21][id len][requestId][payload…]`.
final class PluginOutputFrame extends PluginFrame {
  const PluginOutputFrame({required this.requestId, required this.payload});
  final String requestId;
  final Uint8List payload;
}

/// `[0x22][id len][requestId][header len u16 BE][header JSON][payload…]`.
final class PluginInputFrame extends PluginFrame {
  const PluginInputFrame({
    required this.requestId,
    required this.pluginId,
    required this.method,
    required this.payload,
  });
  final String requestId;
  final String pluginId;
  final String method;
  final Uint8List payload;
}

/// Host-route frame: `[0x30][routeId len u16 BE][routeId][payload…]`.
/// Carried for routing only — the enclosed frame is **not** unwrapped
/// (plan §3.6: `hosts.route.*` is not exposed).
final class HostRouteFrame extends BinaryFrame {
  const HostRouteFrame({required this.routeId, required this.payload});
  final String routeId;
  final Uint8List payload;
}

/// Diff frames (`DiffFrame`, diff.ts).
sealed class DiffFrame extends BinaryFrame {
  const DiffFrame();
}

/// One highlighted run inside a diff line.
class DiffRun {
  const DiffRun({required this.style, required this.length});

  /// Style name from `DIFF_HIGHLIGHT_STYLES`, or null (index 0).
  final String? style;
  final int length;
}

/// One stream line: `flags(128=hasRuns)|kindIdx`, length-prefixed content,
/// LEB128 run count, then `(styleIdx u8, length LEB128)*`.
class DiffStreamLine {
  const DiffStreamLine({required this.kind, required this.content, this.runs});

  /// `context | add | remove | header`.
  final String kind;
  final String content;
  final List<DiffRun>? runs;
}

/// One diff hunk.
class DiffHunk {
  const DiffHunk({
    required this.oldStart,
    required this.oldCount,
    required this.newStart,
    required this.newCount,
    required this.lines,
  });
  final int oldStart;
  final int oldCount;
  final int newStart;
  final int newCount;
  final List<DiffStreamLine> lines;
}

/// One entry of a `DiffBegin` frame.
class DiffEntry {
  const DiffEntry({
    required this.path,
    required this.oldPath,
    required this.change,
    required this.content,
    required this.additions,
    required this.deletions,
    required this.body,
  });
  final String path;
  final String? oldPath;

  /// `added | modified | deleted | renamed`.
  final String change;

  /// `text | binary`.
  final String content;
  final int additions;
  final int deletions;
  final bool body;
}

/// `0x40` begin frame.
final class DiffBeginFrame extends DiffFrame {
  const DiffBeginFrame({
    required this.slot,
    required this.revision,
    required this.baseRevision,
    required this.baseSha,
    required this.headSha,
    required this.mergeBaseSha,
    required this.entries,
  });
  final int slot;
  final int revision;
  final int baseRevision;
  final String baseSha;
  final String headSha;
  final String mergeBaseSha;
  final List<DiffEntry> entries;
}

/// One file body inside a `DiffBodies` frame.
class DiffFileBody {
  const DiffFileBody({required this.path, required this.hunks});
  final String path;
  final List<DiffHunk> hunks;
}

/// `0x41` bodies frame.
final class DiffBodiesFrame extends DiffFrame {
  const DiffBodiesFrame({
    required this.slot,
    required this.revision,
    required this.files,
  });
  final int slot;
  final int revision;
  final List<DiffFileBody> files;
}

/// `0x42` end frame.
final class DiffEndFrame extends DiffFrame {
  const DiffEndFrame({
    required this.slot,
    required this.revision,
    required this.diffTooLarge,
    required this.omitted,
    this.errorCode,
    this.errorMessage,
  });
  final int slot;
  final int revision;
  final bool diffTooLarge;
  final List<String> omitted;

  /// One of `NOT_GIT_REPO | REF_NOT_FOUND | INVALID_COMPARE |
  /// TOO_MANY_SUBSCRIPTIONS | UNKNOWN`, null when the frame carried none.
  final String? errorCode;
  final String? errorMessage;
}

/// Malformed diff frame (the reference throws; other domains return null).
class InvalidDiffFrameError extends Error {
  InvalidDiffFrameError(this.message);
  final String message;
  @override
  String toString() => 'InvalidDiffFrameError: $message';
}

// ---------------------------------------------------------------------------
// Encoders (client -> daemon directions; tests also use them as fixtures)
// ---------------------------------------------------------------------------

/// `[opcode][slot u8][payload…]` (encodeTerminalStreamFrame).
Uint8List encodeTerminalFrame({
  required int opcode,
  required int slot,
  Uint8List? payload,
}) {
  final p = payload ?? Uint8List(0);
  final bytes = Uint8List(2 + p.length);
  bytes[0] = opcode;
  bytes[1] = slot & 0xff;
  bytes.setRange(2, bytes.length, p);
  return bytes;
}

/// FileBegin wire bytes (encodeFileTransferFrame, FileBegin branch).
Uint8List encodeFileBeginFrame({
  required String requestId,
  required FileBeginMetadata metadata,
}) {
  final idBytes = _encodeId(requestId, 'File transfer requestId');
  final metaBytes = utf8.encode(_fileBeginMetadataToJson(metadata));
  if (metaBytes.length > 0xffff) {
    throw RangeError('FileBegin metadata is too long');
  }
  final bytes = Uint8List(4 + idBytes.length + metaBytes.length);
  bytes[0] = FileOpcode.fileBegin;
  bytes[1] = idBytes.length;
  bytes.setRange(2, 2 + idBytes.length, idBytes);
  final metaLenOffset = 2 + idBytes.length;
  bytes[metaLenOffset] = (metaBytes.length >> 8) & 0xff;
  bytes[metaLenOffset + 1] = metaBytes.length & 0xff;
  bytes.setRange(metaLenOffset + 2, bytes.length, metaBytes);
  return bytes;
}

/// FileChunk / FileEnd wire bytes.
Uint8List encodeFileChunkFrame({
  required String requestId,
  Uint8List? payload,
}) => _encodeIdFrame(FileOpcode.fileChunk, requestId, payload ?? Uint8List(0));

/// FileEnd wire bytes (no body).
Uint8List encodeFileEndFrame({required String requestId}) =>
    _encodeIdFrame(FileOpcode.fileEnd, requestId, Uint8List(0));

Uint8List _encodeIdFrame(int opcode, String id, Uint8List payload) {
  final idBytes = _encodeId(id);
  final bytes = Uint8List(2 + idBytes.length + payload.length);
  bytes[0] = opcode;
  bytes[1] = idBytes.length;
  bytes.setRange(2, 2 + idBytes.length, idBytes);
  bytes.setRange(2 + idBytes.length, bytes.length, payload);
  return bytes;
}

Uint8List _encodeId(String id, [String label = 'Frame ID']) {
  final bytes = utf8.encode(id);
  if (bytes.isEmpty) throw RangeError('$label is required');
  if (bytes.length > 0xff) throw RangeError('$label is too long');
  return bytes;
}

String _fileBeginMetadataToJson(FileBeginMetadata m) {
  return jsonEncode(<String, dynamic>{
    'mime': m.mime,
    'size': m.size,
    'encoding': m.encoding,
    'modifiedAt': m.modifiedAt,
    if (m.revision != null) 'revision': m.revision,
    if (m.fileName != null) 'fileName': m.fileName,
  });
}

/// Plugin event/output wire bytes.
Uint8List encodePluginEventFrame(String subscriptionId, Uint8List payload) =>
    _encodeIdFrame(PluginFrameOpcode.event, subscriptionId, payload);

/// Plugin output wire bytes.
Uint8List encodePluginOutputFrame(String requestId, Uint8List payload) =>
    _encodeIdFrame(PluginFrameOpcode.output, requestId, payload);

/// Plugin input wire bytes (header JSON `{pluginId, method}`).
Uint8List encodePluginInputFrame({
  required String requestId,
  required String pluginId,
  required String method,
  required Uint8List payload,
}) {
  final header = utf8.encode(
    jsonEncode(<String, dynamic>{'pluginId': pluginId, 'method': method}),
  );
  if (header.length > 0xffff) {
    throw RangeError('Plugin input header is too long');
  }
  final prefix = Uint8List(2 + header.length);
  prefix[0] = (header.length >> 8) & 0xff;
  prefix[1] = header.length & 0xff;
  prefix.setRange(2, prefix.length, header);
  return _encodeIdFrame(
    PluginFrameOpcode.input,
    requestId,
    Uint8List.fromList(<int>[...prefix, ...payload]),
  );
}

// ---------------------------------------------------------------------------
// Decoders + demux
// ---------------------------------------------------------------------------

/// Routes one binary wire frame to its domain, mirroring
/// `decodeBinaryFrame`. Returns null for unknown opcodes and for
/// malformed terminal/file/plugin/host-route frames. Throws
/// [InvalidDiffFrameError] for malformed diff frames (reference parity).
BinaryFrame? decodeBinaryFrame(Uint8List bytes) {
  if (bytes.isEmpty) return null;
  final opcode = bytes[0];
  if (DiffOpcode.begin <= opcode && opcode <= DiffOpcode.end) {
    return decodeDiffFrame(bytes);
  }
  if (opcode == hostRouteOpcode) return _decodeHostRouteFrame(bytes);
  if (TerminalOpcode.isTerminal(opcode)) return _decodeTerminalFrame(bytes);
  if (FileOpcode.isFile(opcode)) return _decodeFileTransferFrame(bytes);
  if (PluginFrameOpcode.isPlugin(opcode)) return _decodePluginFrame(bytes);
  return null;
}

TerminalFrame? _decodeTerminalFrame(Uint8List bytes) {
  if (bytes.length < 2) return null;
  return TerminalFrame(
    opcode: bytes[0],
    slot: bytes[1],
    payload: Uint8List.sublistView(bytes, 2),
  );
}

FileTransferFrame? _decodeFileTransferFrame(Uint8List bytes) {
  if (bytes.length < 2) return null;
  final opcode = bytes[0];
  final idLength = bytes[1];
  if (idLength == 0 || idLength > bytes.length - 2) return null;
  final requestId = _decodeUtf8Lossy(
    Uint8List.sublistView(bytes, 2, 2 + idLength),
  );
  final body = Uint8List.sublistView(bytes, 2 + idLength);
  if (opcode == FileOpcode.fileBegin) {
    if (body.length < 2) return null;
    final metaLength = (body[0] << 8) | body[1];
    if (metaLength != body.length - 2) return null;
    final metadata = _parseFileBeginMetadata(
      _tryDecodeJson(Uint8List.sublistView(body, 2)),
    );
    if (metadata == null) return null;
    return FileBeginFrame(requestId: requestId, metadata: metadata);
  }
  if (opcode == FileOpcode.fileChunk) {
    return FileChunkFrame(
      requestId: requestId,
      payload: Uint8List.fromList(body),
    );
  }
  // FileEnd: body must be empty.
  if (body.isNotEmpty) return null;
  return FileEndFrame(requestId: requestId);
}

PluginFrame? _decodePluginFrame(Uint8List bytes) {
  if (bytes.length < 2) return null;
  final opcode = bytes[0];
  final idLength = bytes[1];
  if (idLength == 0 || idLength > bytes.length - 2) return null;
  final id = _decodeUtf8Lossy(Uint8List.sublistView(bytes, 2, 2 + idLength));
  final body = Uint8List.sublistView(bytes, 2 + idLength);
  if (opcode == PluginFrameOpcode.event) {
    return PluginEventFrame(
      subscriptionId: id,
      payload: Uint8List.fromList(body),
    );
  }
  if (opcode == PluginFrameOpcode.output) {
    return PluginOutputFrame(requestId: id, payload: Uint8List.fromList(body));
  }
  if (body.length < 2) return null;
  final headerLength = (body[0] << 8) | body[1];
  if (headerLength > body.length - 2) return null;
  final header = _tryDecodeJson(
    Uint8List.sublistView(body, 2, 2 + headerLength),
  );
  if (header is! Map) return null;
  final pluginId = header['pluginId'];
  final method = header['method'];
  if (pluginId is! String ||
      pluginId.isEmpty ||
      method is! String ||
      method.isEmpty) {
    return null;
  }
  return PluginInputFrame(
    requestId: id,
    pluginId: pluginId,
    method: method,
    payload: Uint8List.fromList(Uint8List.sublistView(body, 2 + headerLength)),
  );
}

HostRouteFrame? _decodeHostRouteFrame(Uint8List bytes) {
  if (bytes.length < 3) return null;
  final length = (bytes[1] << 8) | bytes[2];
  if (length == 0 || length > 256 || bytes.length < 3 + length) return null;
  if (bytes.length - 3 - length > maxRoutedPayloadBytes) return null;
  final String routeId;
  try {
    routeId = utf8.decode(Uint8List.sublistView(bytes, 3, 3 + length));
  } on FormatException {
    return null;
  }
  return HostRouteFrame(
    routeId: routeId,
    payload: Uint8List.fromList(Uint8List.sublistView(bytes, 3 + length)),
  );
}

FileBeginMetadata? _parseFileBeginMetadata(Object? parsed) {
  if (parsed is! Map) return null;
  final mime = parsed['mime'];
  final size = parsed['size'];
  final encoding = parsed['encoding'];
  final modifiedAt = parsed['modifiedAt'];
  if (mime is! String || mime.isEmpty) return null;
  if (size is! num ||
      !size.isFinite ||
      size < 0 ||
      size != size.truncateToDouble()) {
    return null;
  }
  if (encoding != 'utf-8' && encoding != 'binary') return null;
  if (modifiedAt is! String) return null;
  final revision = parsed['revision'];
  final fileName = parsed['fileName'];
  if (revision != null && revision is! String) return null;
  if (fileName != null && fileName is! String) return null;
  return FileBeginMetadata(
    mime: mime,
    size: size.toInt(),
    encoding: encoding as String,
    modifiedAt: modifiedAt,
    revision: revision as String?,
    fileName: fileName as String?,
  );
}

Object? _tryDecodeJson(Uint8List bytes) {
  try {
    return jsonDecode(utf8.decode(bytes));
  } catch (_) {
    return null;
  }
}

String _decodeUtf8Lossy(Uint8List bytes) =>
    utf8.decode(bytes, allowMalformed: true);

// ---------------------------------------------------------------------------
// Diff frames (diff.ts): LEB128 + enum tables
// ---------------------------------------------------------------------------

/// `DIFF_HIGHLIGHT_STYLES` (diff.ts): index 0 = null (unstyled).
const List<String?> diffHighlightStyles = <String?>[
  null,
  'keyword',
  'comment',
  'string',
  'number',
  'literal',
  'function',
  'definition',
  'class',
  'type',
  'tag',
  'attribute',
  'property',
  'variable',
  'operator',
  'punctuation',
  'regexp',
  'escape',
  'meta',
  'heading',
  'link',
  'diffAddition',
  'diffDeletion',
];

const List<String> _diffChanges = <String>[
  'added',
  'modified',
  'deleted',
  'renamed',
];
const List<String> _diffContents = <String>['text', 'binary'];
const List<String> _diffKinds = <String>['context', 'add', 'remove', 'header'];
const List<String?> _diffErrors = <String?>[
  null,
  'NOT_GIT_REPO',
  'REF_NOT_FOUND',
  'INVALID_COMPARE',
  'TOO_MANY_SUBSCRIPTIONS',
  'UNKNOWN',
];

/// Decodes one diff frame. Throws [InvalidDiffFrameError] on any
/// structural violation (reference parity — demux does not swallow).
DiffFrame decodeDiffFrame(Uint8List bytes) {
  final reader = _DiffReader(bytes);
  final opcode = reader.byte();
  final slot = reader.byte();
  if (reader.byte() != 1) {
    throw InvalidDiffFrameError('Unknown diff version');
  }
  final revision = reader.uint();
  final DiffFrame frame;
  if (opcode == DiffOpcode.begin) {
    final baseRevision = reader.uint();
    final baseSha = reader.str();
    final headSha = reader.str();
    final mergeBaseSha = reader.str();
    final count = reader.count();
    final entries = <DiffEntry>[];
    for (var i = 0; i < count; i++) {
      final path = reader.str();
      final oldPathRaw = reader.str();
      final change = _enumAt(_diffChanges, reader.byte());
      final content = _enumAt(_diffContents, reader.byte());
      final additions = reader.uint();
      final deletions = reader.uint();
      final bodyByte = reader.byte();
      if (bodyByte > 1 || (content == 'binary' && bodyByte == 1)) {
        throw InvalidDiffFrameError('Invalid entry body');
      }
      entries.add(
        DiffEntry(
          path: path,
          oldPath: oldPathRaw.isEmpty ? null : oldPathRaw,
          change: change,
          content: content,
          additions: additions,
          deletions: deletions,
          body: bodyByte == 1,
        ),
      );
    }
    frame = DiffBeginFrame(
      slot: slot,
      revision: revision,
      baseRevision: baseRevision,
      baseSha: baseSha,
      headSha: headSha,
      mergeBaseSha: mergeBaseSha,
      entries: entries,
    );
  } else if (opcode == DiffOpcode.bodies) {
    final count = reader.count();
    final files = <DiffFileBody>[];
    for (var i = 0; i < count; i++) {
      final path = reader.str();
      final hunkCount = reader.count();
      final hunks = <DiffHunk>[];
      for (var h = 0; h < hunkCount; h++) {
        final oldStart = reader.uint();
        final oldCount = reader.uint();
        final newStart = reader.uint();
        final newCount = reader.uint();
        final lineCount = reader.count();
        final lines = <DiffStreamLine>[];
        for (var l = 0; l < lineCount; l++) {
          lines.add(_readDiffLine(reader));
        }
        hunks.add(
          DiffHunk(
            oldStart: oldStart,
            oldCount: oldCount,
            newStart: newStart,
            newCount: newCount,
            lines: lines,
          ),
        );
      }
      files.add(DiffFileBody(path: path, hunks: hunks));
    }
    frame = DiffBodiesFrame(slot: slot, revision: revision, files: files);
  } else if (opcode == DiffOpcode.end) {
    final flags = reader.byte();
    if (flags > 1) throw InvalidDiffFrameError('Unknown flags');
    final count = reader.count();
    final omitted = <String>[];
    for (var i = 0; i < count; i++) {
      omitted.add(reader.str());
    }
    final code = _enumAt(_diffErrors, reader.byte());
    final message = reader.str();
    frame = DiffEndFrame(
      slot: slot,
      revision: revision,
      diffTooLarge: flags == 1,
      omitted: omitted,
      errorCode: code,
      errorMessage: code != null ? message : null,
    );
  } else {
    throw InvalidDiffFrameError('Unknown diff opcode');
  }
  reader.done();
  return frame;
}

DiffStreamLine _readDiffLine(_DiffReader reader) {
  final flags = reader.byte();
  final type = _enumAt(_diffKinds, flags & 127);
  final content = reader.str();
  final count = reader.count();
  final hasRuns = (flags & 128) != 0;
  if (!hasRuns) {
    if (count != 0) throw InvalidDiffFrameError('Runs without flag');
    return DiffStreamLine(kind: type, content: content);
  }
  final runs = <DiffRun>[];
  for (var i = 0; i < count; i++) {
    final styleIndex = reader.byte();
    final style = styleIndex < diffHighlightStyles.length
        ? diffHighlightStyles[styleIndex]
        : null;
    final length = reader.uint();
    if (length <= 0) throw InvalidDiffFrameError('Invalid run length');
    runs.add(DiffRun(style: style, length: length));
  }
  final line = DiffStreamLine(kind: type, content: content, runs: runs);
  final covered = runs.fold<int>(0, (sum, r) => sum + r.length);
  if (covered != content.length) {
    throw InvalidDiffFrameError('Runs do not cover line');
  }
  return line;
}

T _enumAt<T>(List<T> values, int index) {
  if (index >= values.length) {
    throw InvalidDiffFrameError('Unknown enum value');
  }
  return values[index];
}

/// LEB128 varint reader with the reference's guards: ≤8 bytes, safe-int
/// range, count bounded by remaining bytes.
class _DiffReader {
  _DiffReader(this.bytes);
  final Uint8List bytes;
  int _offset = 0;

  int byte() {
    if (_offset >= bytes.length) {
      throw InvalidDiffFrameError('Truncated diff frame');
    }
    return bytes[_offset++];
  }

  int uint() {
    var value = 0;
    var factor = 1;
    for (var i = 0; i < 8; i++) {
      final byte = this.byte();
      value += (byte & 127) * factor;
      if (value > 9007199254740991) {
        throw InvalidDiffFrameError('Integer overflow');
      }
      if (byte < 128) return value;
      factor *= 128;
    }
    throw InvalidDiffFrameError('Invalid varint');
  }

  int count() {
    final value = uint();
    if (value > bytes.length - _offset) {
      throw InvalidDiffFrameError('Count exceeds frame');
    }
    return value;
  }

  String str() {
    final size = count();
    final start = _offset;
    _offset += size;
    try {
      return utf8.decode(
        Uint8List.sublistView(bytes, start, start + size),
        allowMalformed: false,
      );
    } on FormatException {
      throw InvalidDiffFrameError('Invalid UTF-8');
    }
  }

  void done() {
    if (_offset != bytes.length) {
      throw InvalidDiffFrameError('Trailing bytes');
    }
  }
}

/// LEB128 encoding used by tests/fixtures to build wire frames
/// (production never encodes diff frames — the daemon sends them).
Uint8List encodeLeb128Uint(int value) {
  if (value < 0) throw RangeError('invalid unsigned integer');
  final bytes = <int>[];
  var remaining = value;
  do {
    final next = remaining % 128;
    remaining ~/= 128;
    bytes.add(next + (remaining > 0 ? 128 : 0));
  } while (remaining > 0);
  return Uint8List.fromList(bytes);
}
