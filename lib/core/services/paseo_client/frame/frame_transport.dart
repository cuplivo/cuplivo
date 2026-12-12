/// `0x31` frame-transport envelopes (pure Dart).
///
/// Port of `ref/paseo/packages/protocol/src/frame-transport.ts`
/// (`FrameTransport.assemble` / `parseEnvelopeHeader`, 0.20.3):
///
///   wire = [0x31][version=1][kind 0=text|1=binary][flags][payload…]
///   flags = START(1) | END(2) | ENCODED(4)
///
/// The envelope splits oversized logical messages into bounded chunks and
/// optionally carries per-frame compression. This first cut implements
/// the **receive side** in full (chunked reassembly with the reference's
/// validation; `ENCODED` frames fail closed because we never negotiate
/// `frameCodecs`) and a send-side chunker ([chunkTransportFrame]) for the
/// paths that must split later. Plain sends never emit `0x31` frames.
///
/// Negotiation (daemon-client-core `applyServerFrameNegotiation`):
/// `enabled` follows `server_info.features.binaryChunkingV1` — the
/// daemon advertises it unilaterally in `server_info`, and the client
/// accepts chunked frames once that flag is true. We never declare
/// `binary_chunking_v1` in hello, so the daemon never chunk-sends to us
/// (websocket-server enables its side only from our hello capability),
/// but the receive path implements the full envelope contract anyway.
///
/// Validation mirrored from the reference:
/// * header: version must be 1, kind ≤ 1, no reserved flag bits;
/// * `ENCODED` without a negotiated codec → protocol error;
/// * any envelope while [FrameTransportAssembler.enabled] is false →
///   protocol error (the reference gate
///   `(!encoded || !(start && end)) && !enabled` admits only encoded
///   single-shots while disabled, and those die at the codec check);
/// * `START` while assembling, or a continuation without `START` →
///   `Invalid chunk sequence`; kind/encoding may not change mid-assembly;
/// * accumulated bytes may not exceed [maxWebSocketMessageBytes].
library;

import 'dart:convert';
import 'dart:typed_data';

/// Envelope opcode byte (`OPCODE` in the reference).
const int frameTransportOpcode = 0x31;

/// The only envelope version understood (byte 1).
const int frameTransportVersion = 1;

/// Envelope header length: opcode, version, kind, flags.
const int frameTransportHeaderBytes = 4;

/// Flag: first chunk of a split message.
const int frameFlagStart = 1;

/// Flag: last chunk of a split message (single-shot frames: START|END).
const int frameFlagEnd = 2;

/// Flag: payload is codec-encoded (deflate-raw when negotiated).
const int frameFlagEncoded = 4;

/// Mask of all defined flags; anything outside is a protocol error.
const int frameFlagsValidMask =
    frameFlagStart | frameFlagEnd | frameFlagEncoded;

/// Decoded frame kind byte: 0 = text (UTF-8), 1 = binary.
const int frameKindText = 0;
const int frameKindBinary = 1;

/// `MAX_WEBSOCKET_MESSAGE_BYTES` (websocket-message-limit.ts, 0.20.3):
/// the logical-message ceiling for assembled and decoded frames.
const int maxWebSocketMessageBytes = 32 * 1024 * 1024;

/// A malformed `0x31` envelope or a codec violation. Mirrors the
/// reference's `FrameTransportProtocolError`: on this error the
/// connection must close — the stream can no longer be trusted.
class FrameTransportProtocolError extends Error {
  FrameTransportProtocolError(this.message);
  final String message;
  @override
  String toString() => 'FrameTransportProtocolError: $message';
}

/// A logical transport frame after envelope reassembly: either text
/// ([TextTransportFrame]) or binary ([BinaryTransportFrame]).
sealed class TransportFrame {
  const TransportFrame();
}

/// A text frame, decoded as UTF-8 (fatal on malformed bytes, like the
/// reference's `TextDecoder({fatal: true})`).
final class TextTransportFrame extends TransportFrame {
  const TextTransportFrame(this.text);
  final String text;
}

/// A binary frame, as the demux layer consumes it.
final class BinaryTransportFrame extends TransportFrame {
  const BinaryTransportFrame(this.data);
  final Uint8List data;
}

/// Stateful receive-side assembler for `0x31` envelopes.
///
/// Feed wire frames ([String] text or [Uint8List] bytes) via [feed]:
/// returns the completed logical [TransportFrame], or null while a
/// chunked message is still incomplete. Passthrough frames (anything
/// not starting with `0x31`) return immediately. Throws
/// [FrameTransportProtocolError] on any violation; after a throw the
/// assembler is dead (the reference closes the connection the same way).
class FrameTransportAssembler {
  FrameTransportAssembler({
    this.maxMessageBytes = maxWebSocketMessageBytes,
    this._decodeEncoded,
  });

  /// Whether `0x31` envelopes are accepted at all. Mirrors the
  /// reference's `FrameTransport.enabled`: false until negotiated
  /// (daemon-client-core `applyServerFrameNegotiation` sets it from
  /// `server_info.features.binaryChunkingV1`; websocket-server sets the
  /// far side from our `binary_chunking_v1` hello capability, which we
  /// never declare). While disabled, any envelope frame is a protocol
  /// error — including single-shot ones: the reference gate is
  /// `(!encoded || !(start && end)) && !enabled`, and the only frames
  /// that pass it while disabled are `ENCODED` single-shots, which fail
  /// closed anyway without a negotiated codec.
  bool enabled = false;

  /// Logical-message ceiling applied to assembled and decoded frames.
  final int maxMessageBytes;

  /// Decode for `ENCODED` payloads; null = no codec negotiated, so an
  /// encoded frame fails closed ("Encoded frame received without
  /// negotiated codec").
  final Uint8List Function(Uint8List input, int maxOutputBytes)? _decodeEncoded;

  BytesBuilder? _assembly;
  int _size = 0;
  int _kind = frameKindText;
  bool _assemblyEncoded = false;

  /// True while a chunked message is being assembled.
  bool get isAssembling => _assembly != null;

  /// Feeds one wire frame. Returns the logical frame when complete, or
  /// null when the frame is an incomplete chunk.
  TransportFrame? feed(Object frame) {
    if (frame is String) {
      if (_assembly != null) {
        throw FrameTransportProtocolError('Interrupted chunked message');
      }
      return TextTransportFrame(frame);
    }
    if (frame is! Uint8List) {
      throw FrameTransportProtocolError(
        'Unsupported wire frame type: ${frame.runtimeType}',
      );
    }
    if (frame.isEmpty || frame[0] != frameTransportOpcode) {
      if (_assembly != null) {
        throw FrameTransportProtocolError('Interrupted chunked message');
      }
      return BinaryTransportFrame(Uint8List.fromList(frame));
    }

    final header = _parseEnvelopeHeader(frame);
    final payload = Uint8List.sublistView(frame, frameTransportHeaderBytes);

    // Single-shot encoded fast path (reference assemble()).
    if (header.start && header.end && header.encoded) {
      if (payload.length > maxMessageBytes) {
        throw FrameTransportProtocolError('Logical message too large');
      }
      return _deliverEncoded(Uint8List.fromList(payload), header.kind);
    }

    if (header.start) {
      _assembly = BytesBuilder(copy: false);
      _kind = header.kind;
      _assemblyEncoded = header.encoded;
      _size = 0;
    }
    if (header.kind != _kind) {
      throw FrameTransportProtocolError('Chunk kind changed');
    }
    if (header.encoded != _assemblyEncoded) {
      throw FrameTransportProtocolError('Chunk encoding changed');
    }
    _appendChunk(payload);
    if (!header.end) return null;

    final data = _assembly!.takeBytes();
    final wasEncoded = _assemblyEncoded;
    final assembledKind = _kind;
    _assembly = null;
    _size = 0;
    _assemblyEncoded = false;
    if (wasEncoded) {
      return _deliverEncoded(data, assembledKind);
    }
    return _deliverPlain(data, assembledKind);
  }

  ({int kind, bool start, bool end, bool encoded}) _parseEnvelopeHeader(
    Uint8List frame,
  ) {
    if (frame.length <= frameTransportHeaderBytes ||
        frame[1] != frameTransportVersion ||
        frame[2] > 1 ||
        (frame[3] & ~frameFlagsValidMask) != 0) {
      throw FrameTransportProtocolError('Invalid chunk header');
    }
    final kind = frame[2];
    final flags = frame[3];
    final start = (flags & frameFlagStart) != 0;
    final end = (flags & frameFlagEnd) != 0;
    final encoded = (flags & frameFlagEncoded) != 0;
    if (encoded && _decodeEncoded == null) {
      throw FrameTransportProtocolError(
        'Encoded frame received without negotiated codec',
      );
    }
    if ((!encoded || !(start && end)) && !enabled) {
      throw FrameTransportProtocolError('Invalid chunk header');
    }
    if (start == (_assembly != null)) {
      throw FrameTransportProtocolError('Invalid chunk sequence');
    }
    return (kind: kind, start: start, end: end, encoded: encoded);
  }

  void _appendChunk(Uint8List payload) {
    _size += payload.length;
    if (_size > maxMessageBytes) {
      throw FrameTransportProtocolError('Logical message too large');
    }
    _assembly!.add(payload);
  }

  TransportFrame _deliverEncoded(Uint8List data, int kind) {
    final decode = _decodeEncoded;
    if (decode == null) {
      throw FrameTransportProtocolError(
        'Encoded frame received without negotiated codec',
      );
    }
    final Uint8List decoded;
    try {
      decoded = decode(data, maxMessageBytes);
    } catch (e) {
      throw FrameTransportProtocolError('Encoded frame decode failed: $e');
    }
    if (decoded.length > maxMessageBytes) {
      throw FrameTransportProtocolError(
        'Decoded frame exceeded max size ($maxMessageBytes bytes)',
      );
    }
    return _deliverPlain(decoded, kind);
  }

  TransportFrame _deliverPlain(Uint8List data, int kind) {
    if (kind == frameKindText) {
      try {
        return TextTransportFrame(utf8.decode(data));
      } on FormatException catch (e) {
        throw FrameTransportProtocolError('Invalid UTF-8 in text frame: $e');
      }
    }
    return BinaryTransportFrame(data);
  }
}

/// Splits one logical frame into `0x31` chunk wire bytes, byte-identical
/// to the reference's `sendChunks` (header per chunk, START on the first,
/// END on the last). Returns an empty list when the frame fits in one
/// wire frame of [frameBytes] (no envelope needed).
List<Uint8List> chunkTransportFrame(
  Uint8List bytes, {
  required bool isText,
  required int frameBytes,
}) {
  if (frameBytes <= frameTransportHeaderBytes) {
    throw ArgumentError('Invalid transport frame budget');
  }
  if (bytes.length <= frameBytes) return const [];
  final capacity = frameBytes - frameTransportHeaderBytes;
  final chunks = <Uint8List>[];
  var offset = 0;
  while (offset < bytes.length) {
    final end = offset + capacity < bytes.length
        ? offset + capacity
        : bytes.length;
    final flags =
        (offset == 0 ? frameFlagStart : 0) |
        (end == bytes.length ? frameFlagEnd : 0);
    final wire = Uint8List(frameTransportHeaderBytes + (end - offset));
    wire[0] = frameTransportOpcode;
    wire[1] = frameTransportVersion;
    wire[2] = isText ? frameKindText : frameKindBinary;
    wire[3] = flags;
    wire.setRange(frameTransportHeaderBytes, wire.length, bytes, offset);
    chunks.add(wire);
    offset = end;
  }
  return chunks;
}

/// Wraps one complete logical payload in a single-shot `0x31` envelope
/// (START|END), the form the reference uses for encoded single frames.
/// Plain single frames are normally sent natively instead.
Uint8List encodeSingleFrameEnvelope(
  Uint8List payload, {
  required bool isText,
  required bool encoded,
}) {
  final wire = Uint8List(frameTransportHeaderBytes + payload.length);
  wire[0] = frameTransportOpcode;
  wire[1] = frameTransportVersion;
  wire[2] = isText ? frameKindText : frameKindBinary;
  wire[3] = frameFlagStart | frameFlagEnd | (encoded ? frameFlagEncoded : 0);
  wire.setRange(frameTransportHeaderBytes, wire.length, payload);
  return wire;
}
