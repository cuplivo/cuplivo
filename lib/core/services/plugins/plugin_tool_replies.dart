import 'dart:async';

/// The calls that are waiting for a page to answer them (round A11g).
///
/// A tool that declares `wait: "user"` does not return when its handler does:
/// the call is registered here under the conversation and call id that opened
/// it, the page is opened, and the call stays open until `cuplivo.reply` — or a
/// cancellation — finishes it. Its answer **is** the tool result, which is why
/// nothing is ever written back into a result that already ended.
///
/// One registry for the process, because three unrelated owners meet here: the
/// tool loop (waits), the page (replies through the capability gate), and the
/// surfaces that can cancel (closing the page, collapsing the panel, stopping
/// the generation).
class PluginToolReplies {
  PluginToolReplies();

  /// The process-wide registry. A single instance instead of a provider: the
  /// wait is created inside the tool loop, the reply arrives inside a page
  /// runtime, and neither has the widget tree the other was built from.
  static final PluginToolReplies instance = PluginToolReplies();

  final _waiting = <String, _WaitingCall>{};

  /// Calls answered recently, so a second answer can say "already answered"
  /// rather than "nobody is waiting" — the page's double tap is its own case.
  final _answered = <String>{};
  static const int _answeredMemory = 64;

  /// How many calls are blocked right now. A leak shows up here.
  int get pendingCount => _waiting.length;

  /// True when this exact call is waiting for a page.
  bool isWaiting(String conversationId, String callId) =>
      _waiting.containsKey(_key(conversationId, callId));

  /// The call waiting on [pluginId]'s page in [conversationId], or null.
  ///
  /// A page is (plugin, conversation) — the same key the page context and the
  /// answer path use — and one page holds one call context, so two waits on it
  /// cannot both be answered. Two *different* plugins in one conversation own
  /// two pages and may each wait. The tool handler asks this before it registers
  /// a new call, so a second wait on one page is refused instead of taking the
  /// page away from the call already waiting.
  String? waitingCallId({
    required String pluginId,
    required String conversationId,
  }) {
    for (final waiting in _waiting.values) {
      if (waiting.pluginId == pluginId &&
          waiting.conversationId == conversationId) {
        return waiting.callId;
      }
    }
    return null;
  }

  /// Blocks until the page answers [callId] in [conversationId].
  ///
  /// Never throws: a cancellation is an answer the model reads
  /// (`{ok: false, error: "cancelled", reason: …}`), not an exception that would
  /// lose the explanation. The returned [Future] completes exactly once.
  Future<Map<String, Object?>> wait({
    required String conversationId,
    required String callId,
    required String pluginId,
  }) {
    final key = _key(conversationId, callId);
    final existing = _waiting[key];
    if (existing != null) return existing.completer.future;
    final waiting = _WaitingCall(
      conversationId: conversationId,
      callId: callId,
      pluginId: pluginId,
      completer: Completer<Map<String, Object?>>(),
    );
    _waiting[key] = waiting;
    return waiting.completer.future;
  }

  /// One answer from the page. Returns the envelope the page reads.
  ///
  /// A second answer to the same call is refused by name: the page may fire
  /// twice (a double tap, a render that re-runs), and silently accepting the
  /// second would be a second user move nobody asked for.
  Map<String, Object?> reply({
    required String conversationId,
    required String? callId,
    required String pluginId,
    required Map<String, Object?> payload,
  }) {
    if (callId == null || callId.isEmpty) {
      return <String, Object?>{
        'ok': false,
        'error': 'this page is not answering a tool call',
      };
    }
    final key = _key(conversationId, callId);
    final owning = _waiting[key];
    if (owning != null && owning.pluginId != pluginId) {
      // A page may answer the call its own tab opened, never a sibling plugin's
      // in the same conversation.
      return <String, Object?>{
        'ok': false,
        'error': 'that call belongs to another plugin',
      };
    }
    final waiting = _waiting.remove(key);
    if (waiting == null) {
      if (_answered.contains(key)) {
        return <String, Object?>{'ok': false, 'error': 'already answered'};
      }
      return <String, Object?>{'ok': false, 'error': 'no call is waiting here'};
    }
    _remember(key);
    waiting.completer.complete(payload);
    return <String, Object?>{
      'ok': true,
      'result': <String, Object?>{'answered': true},
    };
  }

  /// Ends a waiting call with a cancellation. No-op when it already answered.
  void cancel({
    required String conversationId,
    String? callId,
    required String reason,
  }) {
    if (callId == null || callId.isEmpty) return;
    final waiting = _waiting.remove(_key(conversationId, callId));
    waiting?.completer.complete(_cancelled(reason));
  }

  /// Ends every call of [conversationId]. Used when the conversation goes away.
  void cancelConversation(String conversationId, {required String reason}) {
    for (final key in List<String>.of(_waiting.keys)) {
      final waiting = _waiting[key]!;
      if (waiting.conversationId != conversationId) continue;
      _waiting.remove(key);
      waiting.completer.complete(_cancelled(reason));
    }
  }

  /// Ends every call that is waiting on one page.
  ///
  /// A page is (plugin, conversation): a `wait` is always tied to a conversation
  /// page, and the owner releases exactly that key (round A11k).
  void cancelPage({
    required String pluginId,
    required String? conversationId,
    required String reason,
  }) {
    if (conversationId == null || conversationId.isEmpty) return;
    for (final key in List<String>.of(_waiting.keys)) {
      final waiting = _waiting[key]!;
      if (waiting.pluginId != pluginId ||
          waiting.conversationId != conversationId) {
        continue;
      }
      _waiting.remove(key);
      waiting.completer.complete(_cancelled(reason));
    }
  }

  /// Ends everything. A stop that leaves one of these behind is a generation
  /// nobody can see still holding a slot.
  void cancelAll({required String reason}) {
    for (final waiting in _waiting.values.toList()) {
      waiting.completer.complete(_cancelled(reason));
    }
    _waiting.clear();
  }

  static Map<String, Object?> _cancelled(String reason) => <String, Object?>{
    'ok': false,
    'error': 'cancelled',
    'reason': reason,
  };

  void _remember(String key) {
    _answered.remove(key);
    _answered.add(key);
    while (_answered.length > _answeredMemory) {
      _answered.remove(_answered.first);
    }
  }

  static String _key(String conversationId, String callId) =>
      '$conversationId\u0000$callId';
}

final class _WaitingCall {
  _WaitingCall({
    required this.conversationId,
    required this.callId,
    required this.pluginId,
    required this.completer,
  });

  final String conversationId;
  final String callId;
  final String pluginId;
  final Completer<Map<String, Object?>> completer;
}
