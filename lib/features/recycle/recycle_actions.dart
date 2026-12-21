import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/services/chat/chat_service.dart';
import '../../core/services/plugins/plugin_folder_policy.dart';
import '../../core/services/plugins/plugin_summary.dart';
import '../../core/services/recycle/recycle_service.dart';
import '../../core/services/business_state_reloader.dart';
import '../../core/services/skills/skills_service.dart';
import '../../features/plugins/providers/plugin_provider.dart';
import '../../features/plugins/widgets/plugin_consent_card.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/widgets/snackbar.dart';

/// The two things a bin entry can do, in one place.
///
/// Both the list and the detail page offer restore and permanent delete, and
/// both have to leave the app consistent afterwards: a restored conversation
/// must appear in the chat list and a restored assistant in the business view,
/// without a restart. The refresh that does it, the confirmation a permanent
/// delete asks for, and the message each outcome produces live here so the two
/// pages cannot drift into saying different things about the same result.
///
/// Nothing here holds state: a page that wants a per-entry spinner owns it.

/// Restores [entry], makes the rows visible, and reports what happened.
///
/// This is the single-entry action: it refreshes what came back and says what
/// happened. [restoreRecycleGroup] is the batch form, which is why this one is
/// not what a loop should call — it would tell the user the same thing once per
/// entry.
Future<RecycleRestoreOutcome> restoreRecycleEntry(
  BuildContext context, {
  required RecycleService service,
  required RecycleEntry entry,
}) async {
  final outcome = await _restoreWithPluginConsent(context, service, entry);
  if (outcome == RecycleRestoreOutcome.restored && context.mounted) {
    await _refreshAfterRestore(context, _RefreshTargets()..add(entry));
  }
  if (!context.mounted) return outcome;
  final l10n = AppLocalizations.of(context);
  if (l10n == null) return outcome;
  showAppSnackBar(
    context,
    message: _outcomeMessage(outcome, l10n),
    type: outcome == RecycleRestoreOutcome.restored
        ? NotificationType.success
        : NotificationType.warning,
  );
  return outcome;
}

/// Restores one entry, asking first for the one kind that needs an answer.
///
/// A plugin folder is code: putting it back installs a program that runs with
/// the capabilities its `plugin.json` declares, so the consent card is shown
/// *before* the service is asked to move anything. A declined card returns
/// [`RecycleRestoreOutcome.consentRequired`] and leaves the entry, the bin and
/// the plugins folder exactly as they were — never an unreviewed, enabled
/// plugin. Every other kind is restored directly.
Future<RecycleRestoreOutcome> _restoreWithPluginConsent(
  BuildContext context,
  RecycleService service,
  RecycleEntry entry,
) async {
  if (entry.type != RecycleEntryType.pluginFolder) {
    return _restoreOne(service, entry);
  }
  final body = await service.bodyDirectory(entry);
  final manifest = body == null ? null : await readPluginManifest(body);
  if (!context.mounted) return RecycleRestoreOutcome.failed;
  if (manifest == null) {
    // No readable manifest means no capability list to show, so there is nothing
    // the user could consent to. The entry stays in the bin.
    return RecycleRestoreOutcome.unreadable;
  }
  final agreed = await showPluginConsent(
    context,
    summary: PluginSummary.fromManifest(
      manifest,
      folder: body!,
      locale: Localizations.localeOf(context).toLanguageTag(),
    ),
    capabilities: manifest.capabilities.toList(),
    modelRoles: manifest.modelRoles,
  );
  if (!agreed) return RecycleRestoreOutcome.consentRequired;
  return _restoreOne(service, entry, pluginConsent: true);
}

/// Restores a whole deletion event as one act: one refresh, one report.
///
/// Every entry keeps its own outcome — a damaged copy is *not* "already back" —
/// but the user hears about the act *once*. A per-entry toast is what a loop over
/// [restoreRecycleEntry] produces, and it buries the summary it then shows under
/// N copies of itself. The three counts keep the summary honest: an entry that
/// could not be restored stays in the bin and is reported as such, rather than
/// folded into the "already back" bucket where it would look like a success.
Future<({int restored, int skipped, int failed})> restoreRecycleGroup(
  BuildContext context, {
  required RecycleService service,
  required List<RecycleEntry> entries,
}) async {
  var restored = 0;
  var skipped = 0;
  var failed = 0;
  final targets = _RefreshTargets();
  // The row the conversations name comes back first. An assistant's cascade is
  // one entity plus its conversations, and restoring a conversation while its
  // assistant is still missing is the state the detail view warns about; the
  // batch should never pass through it, whatever order staging left them in.
  final ordered = [...entries]
    ..sort((x, y) {
      final xIsRow = x.type != RecycleEntryType.conversation;
      final yIsRow = y.type != RecycleEntryType.conversation;
      if (xIsRow != yIsRow) return xIsRow ? -1 : 1;
      return y.deletedAt.compareTo(x.deletedAt);
    });
  for (final entry in ordered) {
    // A plugin folder in a group cannot happen — only a conversation cascade
    // stamps one — and if it ever did, restoring it without the consent card is
    // exactly what must not happen. `consentRequired` counts as not restored.
    final outcome = await _restoreOne(service, entry);
    if (outcome == RecycleRestoreOutcome.restored) {
      restored++;
      targets.add(entry);
    } else if (outcome == RecycleRestoreOutcome.skippedExisting) {
      skipped++;
    } else {
      // `unreadable`, `unsupported`, `workspaceGone`, `conversationGone`,
      // `failed`: the entry is still there because it could not be brought back,
      // which is not "already back" and must not be reported as such.
      failed++;
    }
  }
  if (context.mounted) await _refreshAfterRestore(context, targets);
  if (!context.mounted) {
    return (restored: restored, skipped: skipped, failed: failed);
  }
  final l10n = AppLocalizations.of(context);
  if (l10n == null) {
    return (restored: restored, skipped: skipped, failed: failed);
  }
  // One report for the act: the rows are already the proof of what came back.
  showAppSnackBar(
    context,
    message: failed > 0
        // gen-l10n orders a key's placeholders by name, not by their position in
        // the message: this one is (failed, restored).
        ? l10n.recycleBinGroupRestoreFailed(failed, restored)
        : skipped > 0
        ? l10n.recycleBinGroupRestored(restored, skipped)
        : l10n.recycleBinRestored,
    type: failed > 0 || skipped > 0
        ? NotificationType.warning
        : NotificationType.success,
  );
  return (restored: restored, skipped: skipped, failed: failed);
}

/// One restore, with no UI at all: a throw is `failed`, and the entry is
/// untouched so the user can retry it.
Future<RecycleRestoreOutcome> _restoreOne(
  RecycleService service,
  RecycleEntry entry, {
  bool pluginConsent = false,
}) async {
  try {
    return await service.restore(entry, pluginConsent: pluginConsent);
  } catch (error) {
    debugPrint('recycle: restoring ${entry.id} failed: $error');
    return RecycleRestoreOutcome.failed;
  }
}

/// Asks, then deletes [entry] for good. Returns true when it went.
Future<bool> purgeRecycleEntry(
  BuildContext context, {
  required RecycleService service,
  required RecycleEntry entry,
}) async {
  final l10n = AppLocalizations.of(context);
  if (l10n == null) return false;
  final confirmed = await confirmRecycleAction(
    context,
    title: l10n.recycleBinDeleteForever,
    body: l10n.recycleBinDeleteForeverBody,
    confirmLabel: l10n.recycleBinDeleteForever,
    cancelLabel: l10n.recycleBinCancel,
  );
  if (!confirmed || !context.mounted) return false;
  await service.purge(entry);
  return true;
}

/// Asks, then empties the bin. Returns true when it was cleared.
Future<bool> clearRecycleBin(
  BuildContext context, {
  required RecycleService service,
}) async {
  final l10n = AppLocalizations.of(context);
  if (l10n == null) return false;
  final confirmed = await confirmRecycleAction(
    context,
    title: l10n.recycleBinClearAll,
    body: l10n.recycleBinClearAllBody,
    confirmLabel: l10n.recycleBinClearAll,
    cancelLabel: l10n.recycleBinCancel,
  );
  if (!confirmed || !context.mounted) return false;
  await service.clear();
  return true;
}

/// The confirmation every destructive bin action asks for: the confirm button
/// carries the error colour, because there is no undo on the other side.
Future<bool> confirmRecycleAction(
  BuildContext context, {
  required String title,
  required String body,
  required String confirmLabel,
  required String cancelLabel,
}) async {
  final cs = Theme.of(context).colorScheme;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(cancelLabel),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(confirmLabel, style: TextStyle(color: cs.error)),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// The long explanation behind the bin's info button, used by the storage page
/// and the bin itself so the two describe one set of rules.
Future<void> showRecycleBinInfoDialog(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  if (l10n == null) return;
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(l10n.recycleBinInfoTitle),
      content: Text(l10n.recycleBinInfoBody),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text(l10n.recycleBinInfoClose),
        ),
      ],
    ),
  );
}

String _outcomeMessage(RecycleRestoreOutcome outcome, AppLocalizations l10n) =>
    switch (outcome) {
      RecycleRestoreOutcome.restored => l10n.recycleBinRestored,
      RecycleRestoreOutcome.skippedExisting => l10n.recycleBinRestoreSkipped,
      RecycleRestoreOutcome.unreadable => l10n.recycleBinRestoreUnreadable,
      RecycleRestoreOutcome.workspaceGone => l10n.recycleBinRestoreNoWorkspace,
      RecycleRestoreOutcome.conversationGone =>
        l10n.recycleBinRestoreNoConversation,
      RecycleRestoreOutcome.unsupported => l10n.recycleBinRestoreUnsupported,
      RecycleRestoreOutcome.consentRequired =>
        l10n.recycleBinRestorePluginConsent,
      RecycleRestoreOutcome.failed => l10n.recycleBinRestoreFailed,
    };

/// What a restore has to make visible again, accumulated so a batch can do it
/// once instead of once per entry.
class _RefreshTargets {
  /// Conversations whose rows came back: the chat cache and the draft store.
  final Set<String> conversations = <String>{};

  /// Whether any business row or synced preference came back.
  bool business = false;

  /// Whether a skill's directory came back. Its list is read from disk, so a
  /// restored skill stays invisible until that list is rebuilt.
  bool skills = false;

  /// Whether a plugin folder came back. The plugin list is read from disk too,
  /// and a restored plugin is invisible — and not running — until it refreshes.
  bool plugins = false;

  void add(RecycleEntry entry) {
    switch (entry.type) {
      case RecycleEntryType.conversation:
        conversations.add(entry.key);
      case RecycleEntryType.businessEntity:
      case RecycleEntryType.preference:
        business = true;
      case RecycleEntryType.skillBody:
        // Both halves: the record is a business row, and the body is what the
        // skills list enumerates.
        business = true;
        skills = true;
      case RecycleEntryType.pluginFolder:
        // The code and the record row are both back; the plugin list has to be
        // re-read before the restored plugin appears or starts.
        plugins = true;
      case RecycleEntryType.workspaceFile:
      case RecycleEntryType.sessionOutput:
        // A file on disk: nothing to reload, and the bin's list is what shows it.
        break;
    }
  }
}

/// Makes the restored rows visible without a restart: chat state for a
/// conversation, the business view for a row or a preference. Both seams already
/// exist for the sync apply, which has the same problem.
Future<void> _refreshAfterRestore(
  BuildContext context,
  _RefreshTargets targets,
) async {
  // Every provider is resolved before the first await: they are lookups on this
  // context, and asking for one afterwards would be a use across an async gap.
  final chat = targets.conversations.isEmpty
      ? null
      : _maybe<ChatService>(context);
  final drafts = chat?.composerDrafts;
  final reloader = targets.business
      ? _maybe<BusinessStateReloader>(context)
      : null;
  final skills = targets.skills ? _maybe<SkillsService>(context) : null;
  final plugins = targets.plugins ? _maybe<PluginProvider>(context) : null;
  try {
    // A restored conversation comes back with the draft its delete took, and the
    // delete fenced that id against the store for good: without taking it back
    // the composer cannot open the conversation it just recovered.
    if (drafts != null) {
      for (final id in targets.conversations) {
        await drafts.reloadRestored(id);
      }
    }
    if (chat != null) {
      await chat.reloadAfterExternalChange(
        touchedConversations: targets.conversations,
      );
    }
    if (reloader != null) await reloader.reloadAll();
    // After the row is back: the rescan reads the directory *and* the row, and
    // it is what rebuilds the list the skills pane and the composer read.
    if (skills != null) await skills.rescan();
    if (plugins != null) await plugins.refresh();
  } catch (error) {
    // A provider that cannot reload must not make a completed restore look like
    // a failure; the rows are back and the next load picks them up.
    debugPrint('recycle: refreshing after a restore failed: $error');
  }
}

/// The provider of [T], or null when this page is shown outside the tree that
/// supplies it — a missing refresh seam is not an error worth reporting.
T? _maybe<T extends Object>(BuildContext context) {
  try {
    return context.read<T>();
  } catch (_) {
    return null;
  }
}
