import 'package:flutter/foundation.dart';

import '../database/business_preferences.dart';
import '../models/chat_owner.dart';
import 'assistant_provider.dart';
import 'group_chat_provider.dart';

/// The sidebar's single ordered list of chat owners: assistants and group chats
/// together, in one drag order.
///
/// The order is stored as a plain string list (`assistant:<id>` /
/// `group:<id>`), so it rides the ordinary preference channel — backup, restore
/// and sync — without a new table. Membership is not stored: the sources are
/// the authority for *what exists*, and this provider only remembers *where*.
/// A key whose assistant or group is gone keeps its slot (so a restore returns
/// it to where it was) but is not listed, and a newly created one is appended,
/// so the two can never drift into disagreeing about what the sidebar shows.
class ChatOwnersProvider extends ChangeNotifier {
  ChatOwnersProvider({
    required this.assistants,
    required this.groups,
    required this.preferences,
  }) {
    assistants.addListener(_onSourcesChanged);
    groups.addListener(_onSourcesChanged);
    loaded = _load();
  }

  static const String preferenceKey = 'chat_owner_order_v1';

  final AssistantProvider assistants;
  final GroupChatProvider groups;
  final BusinessPreferences preferences;

  final List<String> _order = <String>[];
  List<ChatOwner> _owners = const <ChatOwner>[];

  late final Future<void> loaded;

  /// Every existing owner, in the user's order.
  List<ChatOwner> get owners => _owners;

  /// The part of the list that sits under no tag header: untagged assistants
  /// plus every group, in order. Tag headers stay assistant-only, which is why
  /// groups land here rather than inventing a tag of their own.
  List<ChatOwner> ungroupedOwners(Set<String> taggedAssistantIds) => [
    for (final owner in _owners)
      if (owner.isGroup || !taggedAssistantIds.contains(owner.id)) owner,
  ];

  /// [items] in the user's drag order, with anything the order does not know
  /// yet left at its tail.
  ///
  /// This is the one projection every surface that lists owners reads: the
  /// sidebar's untagged section and its tag sections, both settings panes, and
  /// the assistant picker. A surface showing one kind of owner passes that
  /// kind's items, so a section of assistants, a section of group chats and the
  /// mixed list all place the same row in the same relative position, and a
  /// created row that the order has not reconciled yet still appears — at the
  /// tail, in source order, instead of vanishing until the next frame.
  List<T> inOwnerOrder<T>(Iterable<T> items, String Function(T item) keyOf) {
    final rank = <String, int>{
      for (var i = 0; i < _owners.length; i++) _owners[i].key: i,
    };
    final indexed = <({int rank, int index, T item})>[
      for (final (index, item) in items.indexed)
        (rank: rank[keyOf(item)] ?? 1 << 20, index: index, item: item),
    ];
    indexed.sort((a, b) {
      final byRank = a.rank.compareTo(b.rank);
      return byRank != 0 ? byRank : a.index.compareTo(b.index);
    });
    return [for (final entry in indexed) entry.item];
  }

  Future<void> _load() async {
    final stored = preferences.getStringList(preferenceKey);
    if (stored != null) {
      _order
        ..clear()
        ..addAll(stored);
    }
    // Read-time default, never a write: the first launch reconciles the seeded
    // assistants into an order, and persisting that order stamped the app's own
    // arrangement as a user choice — last-write-wins then handed a peer's real
    // drag order the factory one (#1152). The stored order is written by a drag,
    // the one action that expresses one.
    _reconcile();
  }

  void _onSourcesChanged() {
    _reconcile();
  }

  /// Rebuilds [owners] from the stored order plus the live sources.
  ///
  /// Never writes. A source change is not a drag: a new owner is appended at
  /// read time anyway, and a deleted one keeps its slot in the *stored* order
  /// (which is what brings a restored owner back where it was), so there is
  /// nothing here that the user's order needs to remember.
  void _reconcile() {
    final available = <String, ChatOwner>{
      for (final assistant in assistants.assistants)
        ChatOwner.assistant(assistant.id).key: ChatOwner.assistant(
          assistant.id,
        ),
      for (final group in groups.groups)
        ChatOwner.group(group.id).key: ChatOwner.group(group.id),
    };
    // A key whose owner is gone keeps its slot instead of being dropped: an
    // owner deleted into the bin and restored later must come back where it
    // was, not at the end of the sidebar. These tombstones are compacted away
    // by the next explicit drag, which rewrites the order from what is visible.
    final previousOwnerKeys = [for (final owner in _owners) owner.key];
    final nextKeys = <String>[];
    final next = <ChatOwner>[];
    final seen = <String>{};
    for (final key in _order) {
      if (!seen.add(key)) continue;
      nextKeys.add(key);
      final owner = available.remove(key);
      if (owner != null) next.add(owner);
    }
    for (final owner in available.values) {
      if (!seen.add(owner.key)) continue;
      nextKeys.add(owner.key);
      next.add(owner);
    }
    final changed =
        !listEquals(_order, nextKeys) ||
        !listEquals(previousOwnerKeys, [for (final owner in next) owner.key]);
    _order
      ..clear()
      ..addAll(nextKeys);
    _owners = List<ChatOwner>.unmodifiable(next);
    if (changed) notifyListeners();
  }

  Future<void> reorder(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;
    if (oldIndex < 0 || oldIndex >= _owners.length) return;
    final list = List<ChatOwner>.of(_owners);
    final moved = list.removeAt(oldIndex);
    list.insert(newIndex.clamp(0, list.length), moved);
    _owners = List<ChatOwner>.unmodifiable(list);
    _order
      ..clear()
      ..addAll([for (final owner in _owners) owner.key]);
    notifyListeners();
    await preferences.setStringList(preferenceKey, List<String>.of(_order));
  }

  /// Moves one owner inside a slice of the order — a tag section, which only
  /// ever holds assistants.
  ///
  /// The slice is filtered, not reordered as a block: every owner outside the
  /// keys keeps its absolute position, so a tag drag never reshuffles the list
  /// it cannot see.
  Future<void> reorderWithin({
    required Set<String> keys,
    required int oldIndex,
    required int newIndex,
  }) async {
    if (oldIndex == newIndex) return;
    final subset = [
      for (final owner in _owners)
        if (keys.contains(owner.key)) owner,
    ];
    if (oldIndex < 0 || oldIndex >= subset.length) return;
    if (newIndex < 0 || newIndex >= subset.length) return;
    final moved = subset.removeAt(oldIndex);
    subset.insert(newIndex, moved);
    var take = 0;
    final next = [
      for (final owner in _owners)
        if (keys.contains(owner.key)) subset[take++] else owner,
    ];
    _owners = List<ChatOwner>.unmodifiable(next);
    _order
      ..clear()
      ..addAll([for (final owner in _owners) owner.key]);
    notifyListeners();
    await preferences.setStringList(preferenceKey, List<String>.of(_order));
  }
}
