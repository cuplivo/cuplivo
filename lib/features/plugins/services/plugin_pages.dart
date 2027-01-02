import 'dart:async';

import '../../../core/services/plugins/plugin_runtime_pool.dart';

/// Who is keeping a plugin page alive (round A11k).
///
/// One name per surface that can put a page on screen. A page with two reasons
/// to live — a side-panel tab *and* a tool call blocked on it — is not killed by
/// the first of them to leave; it is killed when the last one does.
enum PluginPageOwner {
  sidePanel('side-panel'),
  route('route'),
  settingsPanel('settings-panel'),
  workspace('workspace'),
  wait('wait');

  const PluginPageOwner(this.id);

  final String id;
}

/// The one owner of every plugin page: acquire a reference when a surface shows
/// the page, release it when that surface stops, and stop the runtime when the
/// last reference goes.
///
/// Before this, four exits each had their own idea of what closing meant: the
/// side panel stopped on a closed tab, the mobile route only dropped its frame,
/// and the settings panel deliberately kept the document "for next time" — so a
/// page nobody could see stayed alive. The rule is now one sentence: *zero
/// references means zero runtime.* A runtime that outlives its references is an
/// orphan, and [assertNoOrphans] says so out loud.
///
/// The three steps when the last reference goes are ordered:
/// 1. cancel the tool calls blocked on that page (`wait`), so a generation does
///    not sit forever on a page that is gone;
/// 2. dispose the page's engine — the native view — including a throwaway
///    engine a failed prepare created that never entered the pool;
/// 3. stop the client's runtime (the document itself).
class PluginPages {
  PluginPages({this.cancelWaits, this.unmount, this.stop});

  /// The process-wide owner. A singleton because the surfaces that acquire are
  /// widgets and controllers, while the things that stop a page live behind the
  /// plugin provider; neither has the other's widget tree.
  static final PluginPages instance = PluginPages();

  /// Stops the calls blocked on one page. Assigned by [bind].
  void Function(PluginRuntimeKey key, String reason)? cancelWaits;
  void Function(PluginRuntimeKey key)? unmount;
  Future<void> Function(PluginRuntimeKey key)? stop;

  /// Where "stop it" actually happens. Called once by the provider, which is the
  /// only object holding both the engine registry and the client.
  void bind({
    required void Function(PluginRuntimeKey key, String reason) cancelWaits,
    required void Function(PluginRuntimeKey key) unmount,
    required Future<void> Function(PluginRuntimeKey key) stop,
  }) {
    this.cancelWaits = cancelWaits;
    this.unmount = unmount;
    this.stop = stop;
  }

  /// Who holds each page, one entry per *surface*, not per owner name.
  ///
  /// A token identifies a live surface (a page widget, a side-panel tab, one
  /// blocked `wait` call). Two mobile routes on one key both say
  /// `PluginPageOwner.route`; keyed by owner alone the second one would share
  /// the first's reference, so popping one would stop the runtime under the
  /// other. Two surfaces of one owner are two entries here.
  final _pins = <PluginRuntimeKey, Map<Object, PluginPageOwner>>{};

  /// The owners currently keeping [key] alive. Empty means nothing does.
  Set<PluginPageOwner> ownersOf(PluginRuntimeKey key) =>
      Set<PluginPageOwner>.of(_pins[key]?.values ?? const <PluginPageOwner>[]);

  bool isPinned(PluginRuntimeKey key) => (_pins[key]?.isNotEmpty ?? false);

  /// Keeps [key] alive for one surface.
  ///
  /// [token] is the surface's stable identity; it defaults to [owner] for
  /// callers that only know the owner. The same token twice is still one
  /// reference — a surface that rebuilds does not double-pin its own page —
  /// while two tokens are two live surfaces.
  Future<void> acquire(
    PluginRuntimeKey key,
    PluginPageOwner owner, {
    Object? token,
  }) async {
    _pins.putIfAbsent(key, () => <Object, PluginPageOwner>{})[token ?? owner] =
        owner;
  }

  /// Drops [owner]'s reference. When it was the last one, the page stops.
  ///
  /// Releasing an owner that never acquired is a no-op, so a dispose that runs
  /// after a collapse (or twice) cannot stop a page somebody else still holds.
  Future<void> release(
    PluginRuntimeKey key,
    PluginPageOwner owner, {
    Object? token,
    String reason = 'the page was released',
  }) async {
    final pins = _pins[key];
    final id = token ?? owner;
    if (pins == null || pins[id] != owner) return;
    pins.remove(id);
    // Another surface still holds this page, or — the case that is not a leak —
    // a blocked `wait` tool does: a call waiting for the user's move takes its
    // own pin (`PluginPageOwner.wait`, round A11k) so that closing the panel or
    // leaving the route does not withdraw the board from under the answer. Such
    // a call ends on its own exits (the answer, a stopped generation, a deleted
    // conversation, or the page being dropped), never on a surface leaving.
    if (pins.isNotEmpty) return;
    _pins.remove(key);
    await _teardown(key, reason);
  }

  /// Ends every page of [conversationId]. Used when the conversation itself goes
  /// away: nothing of it can be shown again.
  Future<void> releaseConversation(
    String conversationId, {
    String reason = 'the conversation was deleted',
  }) async {
    final keys = _pins.keys
        .where((key) => key.conversationId == conversationId)
        .toList(growable: false);
    for (final key in keys) {
      _pins.remove(key);
      await _teardown(key, reason);
    }
  }

  /// Stops [key] when nothing owns it.
  ///
  /// For the failure paths: a page that could not be prepared, or one whose
  /// surface left while its document was still loading. [release] cannot say
  /// this — it is a no-op when the owner never held a reference, and the runtime
  /// may have been created after the last reference went.
  Future<void> stopIfUnpinned(
    PluginRuntimeKey key, {
    String reason = 'the page was released',
  }) async {
    if (isPinned(key)) return;
    await _teardown(key, reason);
  }

  /// Rebuilds one page without releasing its references.
  ///
  /// The same ordered teardown as the last reference leaving — blocked calls
  /// first, then the engine, then the runtime — but the surfaces still holding
  /// the page keep their pins, so the fresh runtime that follows stays owned.
  Future<void> reload(
    PluginRuntimeKey key, {
    String reason = 'the page was refreshed',
  }) => _teardown(key, reason);

  /// The one ordered teardown: a blocked `wait` is answered first, the native
  /// view is disposed next, and the document runtime stops last.
  Future<void> _teardown(PluginRuntimeKey key, String reason) async {
    cancelWaits?.call(key, reason);
    unmount?.call(key);
    await stop?.call(key);
  }

  /// Every live page must have an owner.
  ///
  /// The default instance is the exception and the reason is structural: it is
  /// the engine behind a footer or a slot, created by a *render*, not by a
  /// surface, and its lifetime is the runtime pool's idle window — there is no
  /// widget that could hold a reference to it. Everything a surface put on
  /// screen (`conv:…`, `settings`, `workspace`) must be pinned, or the page is a
  /// WebView the user cannot see and nothing will ever stop.
  void assertNoOrphans(Iterable<PluginRuntimeKey> liveKeys) {
    final orphans = <PluginRuntimeKey>[
      for (final key in liveKeys)
        if (key.instanceId != PluginRuntimeKey.defaultInstanceId &&
            !isPinned(key))
          key,
    ];
    assert(orphans.isEmpty, 'plugin pages alive with no owner: $orphans');
  }
}
