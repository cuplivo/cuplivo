import 'json_wire.dart';
import 'timeline_item.dart';

/// `AgentTimelineCursorSchema` (messages.ts:2302): `{epoch, seq:int>=0}`.
///
/// `seq` is a *source* sequence position (0 = before the first row, 1 = the
/// epoch's first row). The replica advances it through page spans
/// (`seqStart`/`seqEnd`/`sourceSeqRanges`) without rendering delta rows.
class AgentTimelineCursor {
  const AgentTimelineCursor({required this.epoch, required this.seq});

  final String epoch;
  final int seq;

  factory AgentTimelineCursor.fromWire(Object? v) {
    final m = wireMap(v);
    return AgentTimelineCursor(
      epoch: wireString(m['epoch']),
      seq: _nonNeg(m['seq']),
    );
  }

  static int _nonNeg(Object? v) {
    final n = wireInt(v);
    return n < 0 ? 0 : n;
  }

  @override
  bool operator ==(Object other) =>
      other is AgentTimelineCursor && other.epoch == epoch && other.seq == seq;

  @override
  int get hashCode => Object.hash(epoch, seq);

  @override
  String toString() => 'AgentTimelineCursor($epoch, $seq)';
}

/// `{startSeq, endSeq}` (`AgentTimelineSeqRangeSchema`, messages.ts:5619).
class TimelineSeqRange {
  const TimelineSeqRange({required this.startSeq, required this.endSeq});
  final int startSeq;
  final int endSeq;

  factory TimelineSeqRange.fromWire(Object? v) {
    final m = wireMap(v);
    return TimelineSeqRange(
      startSeq: wireInt(m['startSeq']),
      endSeq: wireInt(m['endSeq']),
    );
  }
}

/// One projected row of a timeline page
/// (`AgentTimelineEntryPayloadSchema`, messages.ts:5624).
///
/// The entry is the unit of page counting (40 projected items per page):
/// a merged assistant/reasoning projection or a whole tool lifecycle is one
/// entry even when it spans many source seqs.
class TimelineEntry {
  const TimelineEntry({
    required this.provider,
    required this.item,
    this.turnId,
    required this.timestamp,
    required this.seqStart,
    required this.seqEnd,
    this.sourceSeqRanges = const [],
    this.collapsed = const [],
    this.turnMetrics,
  });

  /// Raw provider string (free-form provider id).
  final String provider;
  final AgentTimelineItem item;
  final String? turnId;
  final String timestamp;
  final int seqStart;
  final int seqEnd;
  final List<TimelineSeqRange> sourceSeqRanges;

  /// Wire enum values: `assistant_merge | reasoning_merge | tool_lifecycle |
  /// identity`. Kept raw.
  final List<String> collapsed;
  final List<dynamic>? turnMetrics;

  /// The highest source seq this projection covers.
  int get maxSourceSeq {
    var m = seqEnd;
    for (final r in sourceSeqRanges) {
      if (r.endSeq > m) m = r.endSeq;
    }
    return m;
  }

  /// Collapsed kinds present on this entry (empty = a 1:1 source row).
  bool get isMerged => collapsed.isNotEmpty;

  factory TimelineEntry.fromWire(Object? v, PaseoParseStats stats) {
    final m = wireMap(v);
    return TimelineEntry(
      provider: wireString(m['provider']),
      item: AgentTimelineItem.fromWire(m['item'], stats),
      turnId: wireStringOrNull(m['turnId']),
      timestamp: wireString(m['timestamp']),
      seqStart: wireInt(m['seqStart']),
      seqEnd: wireInt(m['seqEnd']),
      sourceSeqRanges: wireList(
        m['sourceSeqRanges'],
        TimelineSeqRange.fromWire,
      ),
      collapsed: wireStringList(m['collapsed']),
      turnMetrics: m['turnMetrics'] is List
          ? List<dynamic>.from(m['turnMetrics'] as List)
          : null,
    );
  }
}

/// `{seq, retireFromSeq}` (`AgentTimelineRetirementSchema`, messages.ts:5638).
/// Active rows anchored in `[retireFromSeq, seq)` leave the conversation;
/// `seq` is the retirement's own position in the sequence.
class TimelineRetirement {
  const TimelineRetirement({required this.seq, required this.retireFromSeq});
  final int seq;
  final int retireFromSeq;

  factory TimelineRetirement.fromWire(Object? v) {
    final m = wireMap(v);
    return TimelineRetirement(
      seq: wireInt(m['seq']),
      retireFromSeq: wireInt(m['retireFromSeq']),
    );
  }
}

/// `{minSeq, maxSeq, nextSeq}` — the response window (messages.ts:5655).
class TimelineWindow {
  const TimelineWindow({
    required this.minSeq,
    required this.maxSeq,
    required this.nextSeq,
  });
  final int minSeq;
  final int maxSeq;
  final int nextSeq;

  factory TimelineWindow.fromWire(Object? v) {
    final m = wireMap(v);
    return TimelineWindow(
      minSeq: wireInt(m['minSeq']),
      maxSeq: wireInt(m['maxSeq']),
      nextSeq: wireInt(m['nextSeq']),
    );
  }
}

/// Fetch directions (`FetchAgentTimelineRequestMessageSchema`, messages.ts:2307).
const timelineDirections = {'tail', 'before', 'after'};

/// `fetch_agent_timeline_response` payload (messages.ts:5643), field for field.
///
/// `reset` = the page is a snapshot tail replacing local state (stale epoch /
/// cold start); `staleCursor` = the requested cursor's epoch is gone;
/// `gap` = the page does not connect to the requested cursor's position.
class FetchTimelinePage {
  const FetchTimelinePage({
    this.requestId = '',
    this.agentId = '',
    this.agentRaw,
    this.direction = 'tail',
    this.projection = 'projected',
    this.epoch = '',
    this.reset = false,
    this.staleCursor = false,
    this.gap = false,
    this.window = const TimelineWindow(minSeq: 0, maxSeq: 0, nextSeq: 0),
    this.startCursor,
    this.endCursor,
    this.hasOlder = false,
    this.hasNewer = false,
    this.mergeWindow,
    this.entries = const [],
    this.retirements = const [],
    this.hasRetirementsField = false,
    this.activeSegmentStartSeq,
    this.error,
  });

  final String requestId;
  final String agentId;

  /// Raw `agent` snapshot object; parsed lazily by callers that need it
  /// (`AgentSnapshot.fromWire`). Kept raw here so page parsing stays cheap.
  final Object? agentRaw;
  final String direction;
  final String projection;
  final String epoch;
  final bool reset;
  final bool staleCursor;
  final bool gap;
  final TimelineWindow window;
  final AgentTimelineCursor? startCursor;
  final AgentTimelineCursor? endCursor;
  final bool hasOlder;
  final bool hasNewer;
  final bool? mergeWindow;
  final List<TimelineEntry> entries;

  /// Page retirements, applied before [entries] (see timeline-sync.md).
  final List<TimelineRetirement> retirements;

  /// True when the wire carried a `retirements` field at all (distinguishes
  /// a daemon without the cap from an empty span).
  final bool hasRetirementsField;
  final int? activeSegmentStartSeq;
  final String? error;

  factory FetchTimelinePage.fromWire(Object? v, PaseoParseStats stats) {
    final m = wireMap(v);
    final start = m['startCursor'];
    final end = m['endCursor'];
    return FetchTimelinePage(
      requestId: wireString(m['requestId']),
      agentId: wireString(m['agentId']),
      agentRaw: m['agent'],
      direction: wireString(m['direction']),
      projection: wireString(m['projection']),
      epoch: wireString(m['epoch']),
      reset: wireBool(m['reset']),
      staleCursor: wireBool(m['staleCursor']),
      gap: wireBool(m['gap']),
      window: TimelineWindow.fromWire(m['window']),
      startCursor: start == null ? null : AgentTimelineCursor.fromWire(start),
      endCursor: end == null ? null : AgentTimelineCursor.fromWire(end),
      hasOlder: wireBool(m['hasOlder']),
      hasNewer: wireBool(m['hasNewer']),
      mergeWindow: wireBoolOrNull(m['mergeWindow']),
      entries: wireList(m['entries'], (e) => TimelineEntry.fromWire(e, stats)),
      retirements: wireList(m['retirements'], TimelineRetirement.fromWire),
      hasRetirementsField: m.containsKey('retirements'),
      activeSegmentStartSeq: wireIntOrNull(m['activeSegmentStartSeq']),
      error: wireStringOrNull(m['error']),
    );
  }
}
