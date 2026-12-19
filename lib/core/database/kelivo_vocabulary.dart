import '../models/backup_target.dart';
import 'business_data.dart';

/// The fork's side of the reverse-import contract: what this build writes that
/// a pinned Kelivo release cannot read, and what it does about it.
///
/// [KelivoVocabulary] and [BackupTarget] are the model in
/// `lib/core/models/backup_target.dart`; this file is the part that needs
/// `BusinessEntityKind`, exactly as `backup_content_filter.dart` relates to
/// `backup_scope.dart`.

/// Every entity key this build writes that [target] cannot read back.
///
/// The one list both halves of the export filter read, and the one the database
/// sanitizer reads to drop the rows those keys describe — a single rule, so an
/// archive can never carry a stripped key beside a surviving row.
Set<String> unreadableEntitySourceKeys(BackupTarget target) => {
  for (final kind in BusinessEntityKind.values)
    if (!target.knowsSourceKey(kind.sourceKey)) kind.sourceKey,
};

/// [values] without the entity keys [target] cannot read.
///
/// Applies to `settings.json` and to `businessEntityRowIds` alike — they leave
/// together, or the archive contradicts itself about which entities it holds.
/// Preference keys are untouched: only keys that name an entity are asked about.
Map<String, T> withoutUnreadableEntityKeys<T>(
  Map<String, T> values,
  BackupTarget target,
) {
  final unreadable = unreadableEntitySourceKeys(target);
  if (unreadable.isEmpty) return values;
  return {
    for (final entry in values.entries)
      if (!unreadable.contains(entry.key)) entry.key: entry.value,
  };
}

/// What happens to one kind a pinned release cannot read, and what its users
/// lose.
typedef UnreadableKindDisposition = ({
  /// What the user gives up, in their terms.
  String loss,

  /// The `conversation.extras` key that points at a row of this kind, or null
  /// when no chat points at one.
  String? conversationLink,
});

/// How a kind a pinned release cannot read leaves the archive — by hand, one
/// entry per kind.
///
/// The pin test refuses a `BusinessEntityKind` that is neither in a vocabulary
/// nor in this table, which is how a new kind is forced to make its
/// reverse-import decision instead of discovering it on a user's device. The
/// record forces both halves of that decision: what the user loses, and whether
/// a chat points at the row. Both halves leave the archive together — a dropped
/// row whose link survived is the self-contradicting archive this rule exists to
/// end — so the sanitizer reads them from here rather than spelling one kind out.
const unreadableKindDispositions = <String, UnreadableKindDisposition>{
  'compression_templates_v1': (
    loss:
        'Compression templates have no Kelivo equivalent. A Kelivo-target '
        'archive drops them; the conversations still travel, and one that used a '
        'dropped template falls back to the built-in prompt.',
    // No chat points at a template through `extras`: the reference lives in the
    // conversation's own compression settings, which is why the app already has
    // a state for "the template this names is gone".
    conversationLink: null,
  ),
  'compression_recipes_v1': (
    loss:
        'Compression recipes have no Kelivo equivalent either. A Kelivo-target '
        'archive drops them; the per-conversation settings that named one still '
        'travel, so the conversation keeps its configuration and loses only the '
        'saved combination.',
    conversationLink: null,
  ),
  'group_chats_v1': (
    loss:
        'Group chats have no Kelivo equivalent. A Kelivo-target archive drops '
        'the group row — its name, avatar, roster and speaker-turn limit — and '
        'the group link on its topics. The topics themselves still travel as '
        'ordinary conversations, but Kelivo shows them ungrouped and cannot '
        'address the group as a sender.',
    conversationLink: 'groupChat.id',
  ),
  'plugins_v1': (
    loss:
        'Plugins have no Kelivo equivalent. A Kelivo-target archive drops the '
        'plugin rows and their folders; the conversations still travel, and a '
        'chat that used a plugin footer simply renders without it.',
    // No chat points at a plugin through `extras`: the slot it contributes is
    // resolved from the installed set at render time.
    conversationLink: null,
  ),
};

/// The extension storage [kind]'s rows live in, for a kind that must be dropped.
///
/// Throws when the kind has none: its rows would survive while its settings key
/// was stripped, which is the failure this rule exists to prevent. A kind stored
/// in its own table needs its own handling before it can be dispositioned, so
/// reaching this is a missing decision, not user input — and a loud stop is the
/// only honest answer, because the half-repair cannot be seen once it ships.
String droppableExtensionKind(BusinessEntityKind kind) {
  final extensionKind = kind.extensionKind;
  if (extensionKind == null) {
    throw StateError('unreadable_extension_kind:${kind.sourceKey}');
  }
  return extensionKind;
}

/// The `conversation.extras` keys that must leave the archive with [kinds].
///
/// Throws for a kind [unreadableKindDispositions] says nothing about: answering
/// "no links" would strip its rows and its settings key while leaving every chat
/// pointing at a row that is no longer there.
List<String> conversationLinksToStrip(Iterable<BusinessEntityKind> kinds) {
  final links = <String>[];
  for (final kind in kinds) {
    final disposition = unreadableKindDispositions[kind.sourceKey];
    if (disposition == null) {
      throw StateError('unreadable_kind_disposition:${kind.sourceKey}');
    }
    final link = disposition.conversationLink;
    if (link != null) links.add(link);
  }
  return links;
}
