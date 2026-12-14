import 'dart:typed_data';

import 'noise_nk.dart';

/// Authenticated application-frame framing over Noise transport messages
/// (Paseo relay protected records).
///
/// One application frame becomes one wire record. Every Noise transport
/// message (chunk) carries, inside its authenticated plaintext, the frame
/// kind, FIRST and FINAL flags, and the total frame length, so a relay cannot
/// merge two records, split one across WebSocket messages, truncate a final
/// chunk, or re-chunk a frame without an authentication failure or a framing
/// violation. Transport AD is always empty, as in Noise §5.
///
///   chunk plaintext = kind(1) || flags(1) || totalLength(u32 BE) || data
///   wire record     = for each chunk: ciphertextLength(u16 BE) || ciphertext

enum FrameKind { text, binary }

const int _kindText = 0x00;
const int _kindBinary = 0x01;
const int _flagFirst = 0x01;
const int _flagFinal = 0x02;
const int _headerBytes = 6;
const int _lengthPrefixBytes = 2;
final Uint8List _emptyAd = Uint8List(0);

/// Largest data payload a single chunk carries.
const int maxChunkDataBytes =
    noiseMaxMessageBytes - noiseTagBytes - _headerBytes; // 65513

/// Largest application frame a record may carry; bounds allocation before
/// decryption.
const int maxFrameBytes = 0xffffffff;

const int _chunkOverheadBytes =
    _lengthPrefixBytes + _headerBytes + noiseTagBytes; // 24

int chunkCount(int frameBytes) => frameBytes <= 0
    ? 1
    : (frameBytes + maxChunkDataBytes - 1) ~/ maxChunkDataBytes;

/// Wire bytes a frame of [frameBytes] occupies once protected.
int protectedRecordByteLength(int frameBytes) =>
    frameBytes + chunkCount(frameBytes) * _chunkOverheadBytes;

Uint8List encodeProtectedRecord(
  FrameKind kind,
  Uint8List frame,
  CipherState sender,
) {
  if (frame.length > maxFrameBytes) {
    throw NoiseProtocolError('frame too large');
  }
  final chunks = chunkCount(frame.length);
  final out = Uint8List(protectedRecordByteLength(frame.length));
  var offset = 0;
  for (var index = 0; index < chunks; index++) {
    final start = index * maxChunkDataBytes;
    final end = start + maxChunkDataBytes < frame.length
        ? start + maxChunkDataBytes
        : frame.length;
    final data = Uint8List.sublistView(frame, start, end);
    final plaintext = Uint8List(_headerBytes + data.length);
    plaintext[0] = kind == FrameKind.text ? _kindText : _kindBinary;
    plaintext[1] =
        (index == 0 ? _flagFirst : 0) | (index == chunks - 1 ? _flagFinal : 0);
    _writeU32(plaintext, 2, frame.length);
    plaintext.setAll(_headerBytes, data);
    final ciphertext = sender.encryptWithAd(_emptyAd, plaintext);
    _writeU16(out, offset, ciphertext.length);
    out.setAll(offset + _lengthPrefixBytes, ciphertext);
    offset += _lengthPrefixBytes + ciphertext.length;
  }
  return out;
}

/// A decoded application frame.
typedef DecodedFrame = ({FrameKind kind, Uint8List data});

/// Decodes one wire record. Chunks are authenticated in order and the receive
/// counter advances per authenticated chunk; any framing violation throws and
/// nothing partial is returned. The caller must close the channel on error.
DecodedFrame decodeProtectedRecord(Uint8List record, CipherState receiver) {
  var offset = 0;
  _RecordAssembly? assembly;
  while (offset < record.length) {
    if (assembly != null && assembly.index >= assembly.expectedChunks) {
      throw NoiseProtocolError('unexpected chunk after final');
    }
    final (chunk, next) = _readChunk(record, offset, receiver);
    offset = next;
    assembly = assembly == null
        ? _startAssembly(chunk, record.length)
        : _continueAssembly(assembly, chunk);
  }
  if (assembly == null) throw NoiseProtocolError('empty record');
  if (assembly.index != assembly.expectedChunks ||
      assembly.written != assembly.totalLength) {
    throw NoiseProtocolError('record incomplete');
  }
  return (kind: assembly.kind, data: assembly.frame);
}

class _Chunk {
  _Chunk({
    required this.kind,
    required this.isFirst,
    required this.isFinal,
    required this.totalLength,
    required this.data,
  });
  final FrameKind kind;
  final bool isFirst;
  final bool isFinal;
  final int totalLength;
  final Uint8List data;
}

class _RecordAssembly {
  _RecordAssembly({
    required this.kind,
    required this.totalLength,
    required this.expectedChunks,
    required this.frame,
  });
  final FrameKind kind;
  final int totalLength;
  final int expectedChunks;
  final Uint8List frame;
  var written = 0;
  var index = 0;
}

(_Chunk, int) _readChunk(Uint8List record, int offset, CipherState receiver) {
  if (record.length - offset < _lengthPrefixBytes) {
    throw NoiseProtocolError('record truncated');
  }
  final ciphertextLength = _readU16(record, offset);
  final start = offset + _lengthPrefixBytes;
  if (ciphertextLength < noiseTagBytes + _headerBytes ||
      ciphertextLength > noiseMaxMessageBytes) {
    throw NoiseProtocolError('invalid chunk length');
  }
  if (record.length - start < ciphertextLength) {
    throw NoiseProtocolError('record truncated');
  }
  final plaintext = receiver.decryptWithAd(
    _emptyAd,
    Uint8List.sublistView(record, start, start + ciphertextLength),
  );
  final flags = plaintext[1];
  if ((flags & ~(_flagFirst | _flagFinal)) != 0) {
    throw NoiseProtocolError('reserved flag set');
  }
  final chunk = _Chunk(
    kind: _decodeKind(plaintext[0]),
    isFirst: (flags & _flagFirst) != 0,
    isFinal: (flags & _flagFinal) != 0,
    totalLength: _readU32(plaintext, 2),
    data: Uint8List.sublistView(plaintext, _headerBytes),
  );
  return (chunk, start + ciphertextLength);
}

_RecordAssembly _startAssembly(_Chunk chunk, int recordByteLength) {
  if (!chunk.isFirst) {
    throw NoiseProtocolError('record does not start with FIRST');
  }
  // The claimed frame length fixes the record's exact wire length. Check it
  // before allocating so a tiny authenticated header cannot demand gigabytes.
  if (protectedRecordByteLength(chunk.totalLength) != recordByteLength) {
    throw NoiseProtocolError('record length mismatch');
  }
  final assembly = _RecordAssembly(
    kind: chunk.kind,
    totalLength: chunk.totalLength,
    expectedChunks: chunkCount(chunk.totalLength),
    frame: Uint8List(chunk.totalLength),
  );
  return _appendChunk(assembly, chunk);
}

_RecordAssembly _continueAssembly(_RecordAssembly assembly, _Chunk chunk) {
  if (chunk.isFirst) {
    throw NoiseProtocolError('FIRST repeated inside record');
  }
  if (chunk.kind != assembly.kind) {
    throw NoiseProtocolError('frame kind changed inside record');
  }
  if (chunk.totalLength != assembly.totalLength) {
    throw NoiseProtocolError('frame length changed inside record');
  }
  return _appendChunk(assembly, chunk);
}

_RecordAssembly _appendChunk(_RecordAssembly assembly, _Chunk chunk) {
  final isLastExpected = assembly.index == assembly.expectedChunks - 1;
  if (chunk.isFinal != isLastExpected) {
    throw NoiseProtocolError('FINAL flag mismatch');
  }
  final expectedData = isLastExpected
      ? assembly.totalLength - assembly.index * maxChunkDataBytes
      : maxChunkDataBytes;
  if (chunk.data.length != expectedData) {
    throw NoiseProtocolError('chunk size mismatch');
  }
  assembly.frame.setAll(assembly.written, chunk.data);
  assembly.written += chunk.data.length;
  assembly.index += 1;
  return assembly;
}

FrameKind _decodeKind(int byte) {
  if (byte == _kindText) return FrameKind.text;
  if (byte == _kindBinary) return FrameKind.binary;
  throw NoiseProtocolError('invalid frame kind');
}

void _writeU16(Uint8List target, int offset, int value) {
  target[offset] = (value >>> 8) & 0xff;
  target[offset + 1] = value & 0xff;
}

int _readU16(Uint8List source, int offset) =>
    (source[offset] << 8) | source[offset + 1];

void _writeU32(Uint8List target, int offset, int value) {
  target[offset] = (value >>> 24) & 0xff;
  target[offset + 1] = (value >>> 16) & 0xff;
  target[offset + 2] = (value >>> 8) & 0xff;
  target[offset + 3] = value & 0xff;
}

int _readU32(Uint8List source, int offset) =>
    (source[offset] << 24) |
    (source[offset + 1] << 16) |
    (source[offset + 2] << 8) |
    source[offset + 3];
