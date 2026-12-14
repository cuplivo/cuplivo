/// Read-only workbench state for one coding-agent host (plan §11 P3):
/// the agents directory plus the selected agent's timeline subscription.
///
/// The controller is a *consumer* of the host's live connection — the
/// [CodingAgentHostProvider] owns the socket; this class borrows
/// [CodingAgentHostProvider.connectionFor] and drives RPCs through
/// [PaseoApi]. It never dials, never closes the connection, and never
/// writes host facts.
///
/// Responsibilities:
/// * directory: first page of `fetch_agents` folded into a
///   [DirectorySync], continuation pages on scroll, explicit refresh;
/// * selection: one timeline subscription at a time — subscribe, catch up
///   (`behind` → tail/after pages until the replica reports current),
///   then live rows land through [PaseoApi.handlePushMessage];
/// * reconnect: when the connection drops, rows already rendered stay;
///   when it returns, the freshness cursor is re-offered and the gap is
///   caught up the same way (the replica guarantees no duplicates).
///
/// Sends, permission answers and every mutation arrive in P4; this
/// controller is deliberately read-only.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/providers/coding_agent_host_provider.dart';
import '../../../core/services/paseo_client/api/paseo_api.dart';
import '../../../core/services/paseo_client/connection/paseo_connection.dart';
import '../../../core/services/paseo_client/models/agent_snapshot.dart';
import '../../../core/services/paseo_client/models/timeline_cursor.dart';
import '../../../core/services/paseo_client/server_requirements.dart';
import '../../../core/services/paseo_client/sync/directory_sync.dart';
import '../../../core/services/paseo_client/sync/timeline_replica.dart';

class CodingAgentWorkbenchController extends ChangeNotifier {
  CodingAgentWorkbenchController({
    required this.hosts,
    required this.assistantId,
  }) {
    hosts.addListener(_onHostChanged);
    _kick();
  }

  final CodingAgentHostProvider hosts;
  final String assistantId;

  PaseoApi? _api;
  PaseoConnection? _connection;
  StreamSubscription<PaseoConnectionState>? _stateSub;
  bool _boundPushHandler = false;
  bool _disposed = false;
  int _generation = 0;

  final DirectorySync<AgentSnapshot> _directory = DirectorySync<AgentSnapshot>(
    idOf: (a) => a.id,
    seqOf: (a) => a.syncSeq,
  );

  bool _directoryLoading = false;
  Object? _directoryError;
  String? _nextCursor;
  bool _hasMore = false;

  String? _selectedAgentId;
  TimelineSubscription? _subscription;
  TimelineReplica? _replica;
  bool _timelineLoading = false;
  Object? _timelineError;
  bool _selectionInFlight = false;

  /// Directory rows in display order (grouping is a presentation concern).
  List<AgentSnapshot> get agents => _directory.entities.values.toList();

  bool get directoryLoading => _directoryLoading;
  Object? get directoryError => _directoryError;
  bool get hasMoreAgents => _hasMore;

  String? get selectedAgentId => _selectedAgentId;
  TimelineReplica? get replica => _replica;

  /// Rows to render: canonical rows followed by the live head — exactly
  /// [TimelineReplica.displayRows], or empty before any subscription.
  List<TimelineEntry> get rows =>
      _replica?.displayRows ?? const <TimelineEntry>[];

  bool get timelineLoading => _timelineLoading;
  Object? get timelineError => _timelineError;

  HostPhase get phase => hosts.phaseOf(assistantId);
  bool get isConnected => phase == HostPhase.connected;

  /// Whether the daemon advertised whole-turn timeline windows; only then
  /// may fetch plans carry `wholeTurns` (timeline-sync.md gate).
  bool get _wholeTurnsSupported {
    final features = _connection?.serverInfo?.features;
    return features?[ServerRequirements.wholeTurnTimeline] == true;
  }

  void _kick() {
    if (hosts.phaseOf(assistantId) == HostPhase.unknown) {
      unawaited(hosts.probeNow(assistantId));
    }
    _onHostChanged();
  }

  void _onHostChanged() {
    if (_disposed) return;
    final connection = hosts.connectionFor(assistantId);
    if (connection == null) {
      if (phase != _lastPhase) {
        _lastPhase = phase;
        _notify();
      }
      return;
    }
    if (!identical(connection, _connection)) {
      _bindConnection(connection);
    }
    final becameConnected =
        phase == HostPhase.connected && _lastPhase != HostPhase.connected;
    if (phase != _lastPhase) {
      _lastPhase = phase;
      _notify();
    }
    if (connection.state == PaseoConnectionState.connected && _api == null) {
      _startConnected();
    } else if (becameConnected &&
        _selectedAgentId != null &&
        _replica != null) {
      // Reconnect with a selection: re-offer the freshness cursor and
      // catch up the gap (the replica guarantees no duplicates).
      unawaited(resyncSelection());
    }
  }

  HostPhase _lastPhase = HostPhase.unknown;

  void _bindConnection(PaseoConnection connection) {
    _connection = connection;
    _api = PaseoApi(connection);
    _stateSub?.cancel();
    _stateSub = connection.states.listen((state) {
      if (_disposed) return;
      if (state == PaseoConnectionState.connected) {
        _startConnected();
      } else if (state == PaseoConnectionState.disconnected) {
        _notify();
      }
    });
    // One owner at a time: our api is the push sink for this connection.
    connection.onPushMessage = _api!.handlePushMessage;
    _boundPushHandler = true;
  }

  void _unbindConnection() {
    _stateSub?.cancel();
    _stateSub = null;
    if (_boundPushHandler && _connection != null) {
      if (identical(_connection!.onPushMessage, _api?.handlePushMessage)) {
        _connection!.onPushMessage = null;
      }
      _boundPushHandler = false;
    }
    _connection = null;
    _api = null;
  }

  Future<void> _startConnected() async {
    final api = _api;
    if (api == null || _disposed) return;
    final generation = _generation;
    await _loadDirectory(generation);
    if (_disposed || generation != _generation) return;
    final selected = _selectedAgentId;
    if (selected != null && _subscription == null && !_selectionInFlight) {
      await _subscribeTo(selected, generation);
    }
    _notify();
  }

  /// Loads (or reloads) the first directory page.
  Future<void> refreshDirectory() async {
    if (_api == null) {
      _kick();
      return;
    }
    await _loadDirectory(_generation);
  }

  Future<void> _loadDirectory(int generation) async {
    final api = _api;
    if (api == null) return;
    _directoryLoading = true;
    _directoryError = null;
    _notify();
    try {
      // Fresh sync target per (re)connect: the request cursor must not
      // leak across connections (a new socket may meet a restarted daemon).
      final page = await api.fetchAgentsInto(_directory, firstPage: true);
      _nextCursor = page.pageInfo.nextCursor;
      _hasMore = page.pageInfo.hasMore && _nextCursor != null;
    } catch (e) {
      if (generation == _generation) _directoryError = e;
    } finally {
      if (generation == _generation) {
        _directoryLoading = false;
        _notify();
      }
    }
  }

  /// Fetches the next directory page, when the daemon said there is one.
  Future<void> loadMoreAgents() async {
    final api = _api;
    final cursor = _nextCursor;
    if (api == null || cursor == null || _directoryLoading) return;
    final generation = _generation;
    _directoryLoading = true;
    _notify();
    try {
      final page = await api.fetchAgentsInto(
        _directory,
        firstPage: false,
        cursor: cursor,
      );
      if (generation != _generation) return;
      _nextCursor = page.pageInfo.nextCursor;
      _hasMore = page.pageInfo.hasMore && _nextCursor != null;
    } catch (e) {
      if (generation == _generation) _directoryError = e;
    } finally {
      if (generation == _generation) {
        _directoryLoading = false;
        _notify();
      }
    }
  }

  /// Selects [agentId]: releases the previous subscription, subscribes to
  /// the new timeline and catches it up. Selection is serialized by
  /// generation so a fast A→B→A tap sequence cannot leak subscriptions.
  Future<void> selectAgent(String agentId) async {
    if (agentId == _selectedAgentId && _subscription != null) return;
    _selectedAgentId = agentId;
    final generation = ++_generation;
    final previous = _subscription;
    _subscription = null;
    _replica = null;
    _timelineError = null;
    if (previous != null) {
      unawaited(previous.close());
    }
    _notify();
    if (_api == null) return;
    await _subscribeTo(agentId, generation);
  }

  Future<void> _subscribeTo(String agentId, int generation) async {
    final api = _api;
    if (api == null || _selectionInFlight) return;
    _selectionInFlight = true;
    _timelineLoading = true;
    _notify();
    try {
      final result = await api.subscribeTimeline(agentId: agentId);
      if (_disposed || generation != _generation) {
        unawaited(result.subscription.close());
        return;
      }
      _subscription = result.subscription;
      _replica = result.subscription.replica;
      if (result.freshness == TimelineFreshness.behind) {
        await _catchUp(agentId, generation);
      }
    } catch (e) {
      if (generation == _generation && !_disposed) {
        _timelineError = e;
      }
    } finally {
      if (generation == _generation && !_disposed) {
        _selectionInFlight = false;
        _timelineLoading = false;
        _notify();
      } else {
        _selectionInFlight = false;
      }
    }
  }

  /// Pulls forward pages until the replica is current (`hasNewer` false)
  /// or the plan runs out. Bounded so a pathological daemon cannot spin
  /// the page forever (each page is one RTT; the bound is generous).
  Future<void> _catchUp(String agentId, int generation) async {
    final api = _api;
    final replica = _replica;
    if (api == null || replica == null) return;
    for (var i = 0; i < 64; i++) {
      if (_disposed || generation != _generation) return;
      final plan = replica.nextAfterPlan(
        wholeTurnsSupported: _wholeTurnsSupported,
      );
      if (plan == null) return;
      final page = await api.fetchTimelineInto(replica, plan, agentId: agentId);
      if (_disposed || generation != _generation) return;
      _notify();
      if (!page.hasNewer) {
        // One more read of the plan: `after` pages that closed the gap
        // report hasNewer=false and nextAfterPlan still returns a plan
        // (it is directional, not a freshness check), so stop here.
        return;
      }
    }
  }

  /// Scroll-up pagination hook (P3 renders the tail; older pages load on
  /// demand when the user scrolls to the top).
  Future<void> loadOlder() async {
    final api = _api;
    final replica = _replica;
    final agentId = _selectedAgentId;
    if (api == null || replica == null || agentId == null) return;
    if (_timelineLoading) return;
    final plan = replica.nextBeforePlan(
      wholeTurnsSupported: _wholeTurnsSupported,
    );
    if (plan == null) return;
    final generation = _generation;
    _timelineLoading = true;
    _notify();
    try {
      await api.fetchTimelineInto(replica, plan, agentId: agentId);
    } catch (e) {
      if (generation == _generation && !_disposed) _timelineError = e;
    } finally {
      if (generation == _generation && !_disposed) {
        _timelineLoading = false;
        _notify();
      }
    }
  }

  /// Re-offers the freshness cursor after a reconnect: `current` means
  /// nothing to pull; `behind` catches up. Called by the page when the
  /// phase flips back to connected with an existing selection.
  Future<void> resyncSelection() async {
    final api = _api;
    final agentId = _selectedAgentId;
    final replica = _replica;
    if (api == null || agentId == null || replica == null) return;
    if (_selectionInFlight) return;
    final generation = _generation;
    _selectionInFlight = true;
    try {
      final result = await api.subscribeTimeline(
        agentId: agentId,
        cursor: replica.endCursor,
      );
      if (_disposed || generation != _generation) {
        unawaited(result.subscription.close());
        return;
      }
      // The re-subscription's replica is fresh; swap it in and release
      // the old feed (its handler is replaced wholesale).
      final old = _subscription;
      _subscription = result.subscription;
      _replica = result.subscription.replica;
      if (old != null) unawaited(old.close());
      if (result.freshness == TimelineFreshness.behind) {
        await _catchUp(agentId, generation);
      }
    } catch (e) {
      if (generation == _generation && !_disposed) _timelineError = e;
    } finally {
      _selectionInFlight = false;
      if (generation == _generation && !_disposed) _notify();
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    hosts.removeListener(_onHostChanged);
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      unawaited(subscription.close());
    }
    _unbindConnection();
    super.dispose();
  }
}
