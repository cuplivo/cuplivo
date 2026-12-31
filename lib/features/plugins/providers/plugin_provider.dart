import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../../core/services/plugins/plugin_catalog.dart';
import '../../../core/services/plugins/plugin_drafts.dart';
import '../../../core/services/plugins/plugin_page_context.dart';
import '../../../core/services/plugins/plugin_renderer.dart';
import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../core/services/plugins/plugin_page_engines.dart';
import '../../../core/services/plugins/plugin_web_client.dart';
import '../services/plugin_pages.dart';
import '../../side_panel/desktop_side_panel_controller.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_data_store.dart';
import '../../../core/services/plugins/plugin_events.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../core/services/plugins/plugin_theme.dart';
import '../../../core/services/plugins/plugin_usage_ledger.dart';
import '../../../core/services/plugins/plugin_tool_replies.dart';
import '../../../core/services/recycle/recycle_service.dart';
import '../../../core/services/plugins/plugin_llm.dart';
import '../../../core/services/plugins/plugin_model_bindings.dart';
import '../../../utils/app_directories.dart';
import '../../../utils/platform_utils.dart';

/// Owns the plugin services for the whole app: one catalog, one client, one
/// creator, created on first use.
///
/// The kernel is ~600 KB, so it is loaded once and kept; the client is only
/// built when a slot or a tool actually needs it. The native engine belongs to
/// `PluginPageEngines`, which an ordinary page view drives (round
/// U-WebView-Host A).
class PluginProvider extends ChangeNotifier {
  PluginProvider({
    required this.directoryLoader,
    this.locale = 'en',
    Future<ByteData> Function(String key)? assets,
    this.writeSyncRow,
    this.readSyncRow,
    this.modelBindings,
    this.llm,
    this.providerNameOf,
    this.assistantNameOf,
    this.modelNameOf,
    this.localeOf,
    this.onRuntimeStopped,
    this.recycle,
  }) : _assets = assets ?? rootBundle.load;

  /// Test hook: counts the runtimes a lifecycle step stopped, without needing
  /// a mounted WebView. Production leaves it null.
  @visibleForTesting
  final void Function(String pluginId)? onRuntimeStopped;

  /// The language the app is showing right now, read at the moment a page asks
  /// rather than copied once: the user can switch language while a plugin page
  /// stays loaded, and a snapshot would leave the page in the old one.
  final String Function()? localeOf;

  /// Display names for the usage ledger. The event carries ids — the same ids
  /// that survive a rename — so the panel would otherwise list a provider and
  /// an assistant by their internal keys. Injected because resolving them means
  /// reading settings and the assistant list, which the plugin layer must not
  /// reach into on its own. Null leaves the ids as they are.
  final String? Function(String providerId)? providerNameOf;
  final String? Function(String assistantId)? assistantNameOf;
  final String? Function(String providerId, String modelId)? modelNameOf;

  /// Writes or removes the business row that tells a peer this plugin exists
  /// — the row is immediate; the folder travels on the next sync cycle. A
  /// null row means "this plugin is gone". Null hook: local-only build.
  final Future<void> Function(String id, Map<String, Object?>? row)?
  writeSyncRow;

  /// The row this device last stored for [id], or null when there is none.
  ///
  /// A re-read is the only way to tell a record that changed from one that did
  /// not, and the difference is the whole reason [_publishRow] may skip: the
  /// manifest digest is computed from this payload, so a row that re-stamps
  /// itself on every refresh hands the peer a digest that never settles. Every
  /// session then plans a send for a row nobody edited, and both devices read
  /// the other's copy as an edit — which is what beat a deletion on both sides.
  final Future<Map<String, Object?>?> Function(String id)? readSyncRow;

  final Future<Directory> Function() directoryLoader;

  /// The device-local recycle bin a replaced or removed folder is preserved in.
  ///
  /// Null in a harness with no bin: the catalog then drops an old copy instead
  /// of staging it, which is the documented best-effort contract of every bin
  /// call — the bin is a safety net, never a condition of an install.
  final RecycleService? recycle;

  /// Follows the UI: the page sets it before each refresh.
  String locale;

  /// The locale [installed]/[available] were labelled in.
  String _labelsLocale = '';
  List<PluginEntry> _entries = const <PluginEntry>[];
  List<PluginManifest> _builtins = const <PluginManifest>[];
  final Future<ByteData> Function(String key) _assets;

  Directory? _directory;
  PluginCatalog? _catalog;
  PluginWebClient? _client;
  PluginDrafts? _draftsStore;

  /// The colours the app is using right now, as the theme scope read them. Kept
  /// so a runtime created after a theme switch is composed with the current
  /// ones.
  Map<String, String> _themeTokens = const <String, String>{};

  /// What enabled plugins have asked the bubbles to look like. Recomputed from
  /// this store every frame, so disabling a plugin is the whole undo.
  final PluginThemeStore _themeStore = PluginThemeStore();

  /// Bumped whenever the applied plugin theme changes, so a surface that draws
  /// bubbles can rebuild without watching the whole provider.
  int get themeRevision => _themeRevision;
  int _themeRevision = 0;

  /// Plugins whose current code was reloaded into the runtime. They stay
  /// "clean" until the next edit changes the folder again.
  final Set<String> _reloaded = <String>{};
  Future<void>? _preparing;
  bool _disposed = false;

  List<PluginSummary> installed = const <PluginSummary>[];

  /// Installed, enabled plugins that contribute `selection.actions`, in a
  /// stable order. Filled by [refresh] so a text selection can build its
  /// toolbar without an await.
  List<PluginSummary> selectionActions = const <PluginSummary>[];
  List<PluginSummary> available = const <PluginSummary>[];
  bool loading = false;
  String? error;

  /// Plugin ids that asked for usage events and are switched on. Recomputed
  /// on every refresh, so a plugin installed mid-session starts receiving
  /// without waiting for a restart.
  List<String> _usageRecipients = const <String>[];

  /// The subset of [_usageRecipients] that also holds `chat.read`: only these
  /// get the content tier of a `generated` event.
  Set<String> _contentRecipients = const <String>{};

  /// Total successful usage-event deliveries, kept as the compatibility
  /// signal for callers that only need "an event was delivered"; the slots
  /// themselves read the per-plugin counts through [slotRevision].
  int get generatedRevision => _generatedRevision;
  int _generatedRevision = 0;

  /// Per-plugin successful delivery counts. One plugin's event must not move
  /// another plugin's slots: a plugin whose own event is still queued (or
  /// whose render is stalled) keeps its old revision until its delivery settles.
  final Map<String, int> _pluginGenerated = <String, int>{};

  /// Per plugin+slot counts from `cuplivo.ui.invalidate`. Kept apart from
  /// [generatedRevision] so an explicit invalidate redraws the slot the plugin
  /// named without redrawing every other slot in the app.
  final Map<String, int> _slotInvalidations = <String, int>{};

  /// What one plugin's contribution to [slot] reads as its revision. Only
  /// this plugin's delivered events and this plugin+slot invalidate move it;
  /// another plugin's delivery cannot redraw this surface.
  int slotRevision(String pluginId, String slot) {
    final generated = _pluginGenerated[pluginId] ?? 0;
    final bumped = _slotInvalidations['$pluginId\u0000$slot'] ?? 0;
    return generated + bumped;
  }

  /// The manifest's scope for one plugin's contribution to [slot]. An
  /// uninstalled/unknown plugin, or a slot without an explicit scope, is the
  /// conversation-scoped default.
  PluginSlotScope slotScopeFor(String pluginId, String slot) {
    for (final summary in installed) {
      if (summary.id == pluginId) return summary.slotScope(slot);
    }
    return PluginSlotScope.conversation;
  }

  StreamSubscription<PluginUsageEvent>? _eventsSub;

  /// One ledger per plugin, kept for the process lifetime: `PluginDataStore`
  /// serialises per instance, so a fresh store per event would let two
  /// read-modify-writes of the same day file interleave and drop a record.
  final Map<String, PluginUsageLedger> _ledgers = <String, PluginUsageLedger>{};

  /// Per plugin, not one global day: with one shared field only the first
  /// recipient's ledger would ever be pruned.
  final Map<String, String> _prunedDay = <String, String>{};

  PluginCatalog get catalog {
    final directory = _directory;
    if (directory == null) {
      throw StateError('PluginProvider is not prepared yet');
    }
    return _catalog ??= PluginCatalog(
      directory: directory,
      assets: _assets,
      recycle: recycle,
    );
  }

  PluginWebClient? get client => _client;

  /// Absolute path to an action's declared SVG, or null when it has none.
  String? actionIconPath(String pluginId, String icon) {
    final directory = _directory;
    if (directory == null || icon.isEmpty) return null;
    return p.join(directory.path, pluginId, icon);
  }

  /// Whether this build can run a plugin at all: a plugin is a page, and a
  /// page needs an embedded WebView.
  bool get supported => PlatformUtils.hasEmbeddedWebView;

  /// What "open this plugin's page" means on the surface that is asking.
  /// A selection action sets it for the duration of one tap, because a page
  /// push needs a context and the provider has none. Returns false when the
  /// surface can no longer open a page (for example its context has gone), so
  /// the author gets a readable refusal rather than a success that did nothing.
  bool Function(String pluginId)? openPanel;

  /// Closes an open panel/workspace for [pluginId], when the surface that owns
  /// it can. [reloadCode] calls this before replacing the document, so the user
  /// never watches old and new code mix in one frame.
  void Function(String pluginId)? closePanel;

  /// Resolves a plugin's model role and asks it. Null in a test, which the
  /// gate then reports as "no model".
  final PluginLlm? llm;

  /// Where the per-role model bindings live. Null in a test, where every role
  /// simply follows the chat model.
  final PluginModelBindings? modelBindings;

  /// What [roleId] is bound to on this device, or null when nothing is bound
  /// (which reads as "follow the chat model").
  Future<PluginModelBinding?> bindingFor(String pluginId, String roleId) async {
    final store = modelBindings;
    if (store == null) return null;
    return store.get(pluginId, roleId);
  }

  Future<void> setBinding(
    String pluginId,
    String roleId,
    PluginModelBinding binding,
  ) async {
    await modelBindings?.set(pluginId, roleId, binding);
    notifyListeners();
  }

  /// The plugin's display name in the current locale, or null when it is not
  /// installed. Sync: it answers from the last refresh.
  String? nameOf(String pluginId) {
    for (final summary in installed) {
      if (summary.id == pluginId) return summary.name;
    }
    return null;
  }

  /// The plugin tool whose qualified function name is [functionName], and the
  /// summary that owns it. A tool without a `card` is still returned: the
  /// caller decides whether it draws an entry.
  ({PluginSummary summary, PluginToolSpec tool})? toolForFunction(
    String functionName,
  ) {
    for (final summary in installed) {
      for (final tool in summary.tools) {
        if (pluginFunctionName(summary.id, tool.name) == functionName) {
          return (summary: summary, tool: tool);
        }
      }
    }
    return null;
  }

  /// Tools a model request may see: enabled plugins that hold `tools` and
  /// whose function id this assistant has switched on. A missing id means off;
  /// an id whose plugin is gone is ignored, never an error.
  List<Map<String, dynamic>> pluginToolDefinitions({
    Iterable<String> enabledToolIds = const <String>[],
  }) {
    final enabled = enabledToolIds.toSet();
    final out = <Map<String, dynamic>>[];
    for (final summary in installed) {
      if (!summary.enabled ||
          !summary.capabilities.contains(PluginCapabilities.tools)) {
        continue;
      }
      for (final tool in summary.tools) {
        if (!enabled.contains(pluginFunctionName(summary.id, tool.name))) {
          continue;
        }
        out.add(tool.toModelDefinition(summary.id, pluginName: summary.name));
      }
    }
    return out;
  }

  /// Runs one plugin tool on its default page instance. The page must exist;
  /// a call never invents a runtime just to make a model happy.
  Future<String> invokeTool(
    String pluginId,
    String toolName,
    Map<String, Object?> args, {
    Map<String, Object?> context = const <String, Object?>{},
  }) async {
    final key = PluginRuntimeKey.plugin(pluginId);
    if (!await preparePageInstance(key)) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'plugin $pluginId has no page to run "$toolName"',
      );
    }
    final client = _client;
    if (client == null) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'plugin runtime is not wired',
      );
    }
    return client.invokeTool(key, toolName, args, context: context);
  }

  /// Hands a tool result to the page this conversation already shows (A11d).
  ///
  /// One page per conversation, so a second call repaints the first page instead
  /// of opening a second one. False when no page is open; the next tab open
  /// loads the newest result from the card it came from.
  Future<bool> pushResult({
    required String pluginId,
    required String conversationId,
    required String callId,
    required Map<String, Object?> params,
  }) async {
    final client = _client;
    if (client == null) return false;
    return client.pushResult(
      PluginRuntimeKey.conversation(pluginId, conversationId),
      conversationId: conversationId,
      callId: callId,
      params: params,
    );
  }

  /// The host, prepared — a slot that renders on first tap cannot wait for
  /// a page to have warmed it up.
  Future<PluginRenderer> renderer() async {
    await _prepare();
    return _client!;
  }

  /// The creator-tool draft store.
  ///
  /// Drafts live under `<appData>/plugins/.drafts`, so the path vocabulary the
  /// model sees is the same one installed plugins use. The catalog's scan, the
  /// list refresh, the plugin sync plane and the backup roots all start from
  /// `plugins/` and either skip dot directories or walk one plugin id at a
  /// time, so `.drafts` is never mistaken for an installed plugin.
  Future<PluginDrafts> drafts() async {
    final existing = _draftsStore;
    if (existing != null) return existing;
    final plugins = await AppDirectories.getPluginsDirectory();
    final root = Directory(p.join(plugins.path, PluginDrafts.draftsDirName));
    return _draftsStore = PluginDrafts(root: root);
  }

  /// The installed folder `plugin_new(from:)` copies into a draft.
  ///
  /// Two failures, kept apart because they are different stories for the
  /// model:
  /// - [PluginDraftFailure.notInstalled]: nothing the user installed carries
  ///   this id — an unsafe id, an installer working name (`.new`, `.old`,
  ///   `.data-stash`), or a folder with no readable `plugin.json`.
  /// - [PluginDraftFailure.invalidManifest]: the folder is there and its
  ///   `plugin.json` no longer validates; the message carries the validator's
  ///   own sentence. A plugin the list still shows as broken is exactly what a
  ///   redraft repairs, so it must not read as "not installed".
  Future<Directory> installedDirectory(String id) async {
    PluginDraftException absent() => PluginDraftException(
      PluginDraftFailure.notInstalled,
      message: 'no installed plugin named "$id"',
    );
    if (!PluginDrafts.isPluginId(id) ||
        !PluginCatalog.isInstalledFolderName(id)) {
      throw absent();
    }
    await _prepare();
    final entry = await catalog.read(id);
    if (entry == null) throw absent();
    if (entry.manifest == null) {
      throw PluginDraftException(
        PluginDraftFailure.invalidManifest,
        message:
            'plugin.json of "$id": ${entry.error ?? 'not a valid manifest'}',
      );
    }
    return Directory(catalog.dirOf(id));
  }

  /// Installs a creator draft: the ordinary all-or-nothing install, with the
  /// record saying the code came from the creator tools.
  ///
  /// The caller has already shown the user what the draft asks for and got an
  /// explicit approval; this method never asks anything.
  Future<PluginManifest> installDraft(PluginDraft draft) async {
    await _prepare();
    final manifest = await catalog.install(draft.directory, source: 'creator');
    await _afterInstall(manifest.id);
    return manifest;
  }

  /// Runs one creator draft once and returns the GenUI source it drew (empty
  /// for a page plugin, whose load is the whole check).
  ///
  /// A throwaway page, a temp data store that is deleted afterwards, and the
  /// creator dry-run grant: only `storage` reaches the page. The 10-second
  /// budget is a kill, not a wait — [PluginWebClient.renderDraft] disposes the
  /// view when it fires, because JavaScript cannot be interrupted in place.
  Future<String> tryDraft({
    required PluginDraft draft,
    required PluginManifest manifest,
    String slot = PluginSlotNames.sidebarFooter,
    Map<String, Object?> inputs = const <String, Object?>{},
    Duration timeout = const Duration(seconds: 10),
  }) async {
    await _prepare();
    final client = _client;
    if (client == null) {
      throw const PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin layer is not ready',
      );
    }
    final store = await Directory.systemTemp.createTemp('cuplivo-plugin-try-');
    try {
      final drafts = await this.drafts();
      return await client.renderDraft(
        draftId: draft.id,
        manifest: manifest,
        readFile: (relative) => drafts.readFile(draft, relative),
        baseUrl: 'file://${draft.directory.path}/',
        storeRoot: store,
        grantedCapabilities: const <String>{PluginCapabilities.storage},
        slot: slot,
        inputs: inputs,
        timeout: timeout,
      );
    } finally {
      try {
        await store.delete(recursive: true);
      } catch (error) {
        debugPrint('plugin try: temp store kept: $error');
      }
    }
  }

  /// Makes sure [pluginId] has a page to show: mounted, document loaded.
  ///
  /// A panel is the plugin's own page made visible, and that page only exists
  /// once a runtime does — which the first slot render creates. Opening from
  /// the list before any slot drew would otherwise show an empty document.
  /// False means the page could not start; the caller says so instead of
  /// leaving a black rectangle on screen.
  Future<bool> preparePage(String pluginId) =>
      preparePageInstance(PluginRuntimeKey.plugin(pluginId));

  /// Prepares one page instance. A side-panel tab passes the key derived from
  /// its tool call; the document is the plugin's own page, but the runtime is
  /// that tab's alone.
  Future<bool> preparePageInstance(
    PluginRuntimeKey key, {
    PluginPageContext? context,
  }) async {
    try {
      await _prepare();
    } catch (error) {
      debugPrint('plugin: cannot prepare the plugin layer: $error');
      return false;
    }
    final client = _client;
    if (client == null) return false;
    try {
      await client.prepareInstance(key, context: context);
      return true;
    } catch (error) {
      debugPrint('plugin: ${key.id} has no page to show: $error');
      return false;
    }
  }

  /// Whether this exact page instance still has a runtime. A side-panel body
  /// uses it to tell "loading" apart from "released".
  bool isPageLive(PluginRuntimeKey key) =>
      _client?.isLiveInstance(key) ?? false;

  /// A conversation is gone: every page it owned goes with it, tabs included.
  ///
  /// Called by the chat layer after a successful delete (round A11k). Nothing of
  /// that conversation can be shown again, so every key is stopped rather than
  /// waiting for a surface to release it.
  Future<void> releaseConversationPages(String conversationId) async {
    await PluginPages.instance.releaseConversation(
      conversationId,
      reason: 'the conversation was deleted',
    );
    DesktopSidePanelController.instance.forgetConversation(conversationId);
  }

  /// The manifest of the bundled copy of [id], or null when it is not shipped.
  ///
  /// Separate from [catalog], which reads what is installed: an update is the
  /// comparison of the two, and the capabilities it adds are the reason to ask
  /// again.
  Future<PluginManifest?> bundledManifest(String id) async {
    try {
      final bytes = await _assets(
        '${PluginCatalog.builtinRoot}$id/${PluginCatalog.manifestName}',
      );
      final decoded = jsonDecode(utf8.decode(assetBytes(bytes)));
      if (decoded is! Map) return null;
      return PluginManifest.fromJson(decoded.cast<String, dynamic>());
    } catch (_) {
      // No sample with that id, or a broken one: the update offer came from the
      // same assets, so there is nothing to add.
      return null;
    }
  }

  /// Loads the kernel and fills the two lists. Safe to call repeatedly.
  void _listenToGenerationEvents() {
    _eventsSub ??= PluginEvents.instance.generated.listen(_recordUsage);
  }

  PluginUsageLedger _ledgerFor(String pluginId) {
    return _ledgers.putIfAbsent(pluginId, () {
      return PluginUsageLedger(
        store: PluginDataStore(
          root: p.join(_directory!.path, pluginId, PluginCatalog.dataDirName),
        ),
      );
    });
  }

  /// The documented 90-day retention, enforced at most once a day.
  Future<void> _pruneOnce(
    String pluginId,
    PluginUsageLedger ledger,
    DateTime at,
  ) async {
    final day = PluginUsageLedger.keyFor(at);
    if (_prunedDay[pluginId] == day) return;
    _prunedDay[pluginId] = day;
    await ledger.prune();
  }

  Future<void> _recordUsage(PluginUsageEvent event) async {
    final directory = _directory;
    if (directory == null) return;
    final labelled = _withNames(event);
    for (final pluginId in _usageRecipients) {
      final ledger = _ledgerFor(pluginId);
      var appended = false;
      try {
        await ledger.append(labelled);
        await _pruneOnce(pluginId, ledger, event.at);
        appended = true;
      } catch (failure) {
        // A plugin that cannot take the record must not break the others.
        debugPrint('plugin $pluginId: usage append failed: $failure');
      }
      // An event for a ledger that did not get this round would be a lie: the
      // plugin would see it (and its own state) while its durable summary
      // stays behind, then a later render would drop a round it never stored.
      // The ledger is the truth, so this plugin simply does not get the event.
      final client = _client;
      if (client != null && appended) {
        unawaited(
          client
              .deliverGenerated(
                pluginId,
                labelled,
                withContent: _contentRecipients.contains(pluginId),
              )
              .then(
                (delivered) {
                  if (!delivered || _disposed) return;
                  // Each plugin's delivery is its own signal: one live page
                  // stalling must not hold back another plugin's redraw. This
                  // follows evaluate completion, not async event-handler
                  // promises (those use cuplivo.ui.invalidate when done).
                  _pluginGenerated[pluginId] =
                      (_pluginGenerated[pluginId] ?? 0) + 1;
                  _generatedRevision++;
                  notifyListeners();
                },
                onError: (Object error, StackTrace stack) {
                  debugPrint('plugin $pluginId: usage delivery failed: $error');
                },
              ),
        );
      }
    }
  }

  /// `cuplivo.ui.invalidate(slot)` reached a live page: mark it dirty and let
  /// the slot view redraw on the next frame. The gate already checked the slot
  /// against the manifest and applied the 2 s throttle.
  void _invalidateSlot(String pluginId, String slot) {
    final key = '$pluginId\u0000$slot';
    _slotInvalidations[key] = (_slotInvalidations[key] ?? 0) + 1;
    if (!_disposed) notifyListeners();
  }

  /// One record with the display names it will carry into the ledger.
  ///
  /// Resolved once, at write time: a ledger is history, and a history that
  /// renames itself whenever a provider or an assistant is renamed is not one.
  PluginUsageEvent _withNames(PluginUsageEvent event) {
    final provider = providerNameOf?.call(event.providerId);
    final modelId = event.modelId;
    final model = modelId == null
        ? null
        : modelNameOf?.call(event.providerId, modelId);
    final assistantId = event.assistantId;
    final assistant = assistantId == null
        ? null
        : assistantNameOf?.call(assistantId);
    if (provider == null && model == null && assistant == null) return event;
    return PluginUsageEvent(
      at: event.at,
      providerId: event.providerId,
      providerName: provider ?? event.providerName,
      modelId: event.modelId,
      modelName: model ?? event.modelName,
      assistantId: assistantId,
      assistantName: assistant ?? event.assistantName,
      conversationId: event.conversationId,
      conversationTitle: event.conversationTitle,
      inputTokens: event.inputTokens,
      outputTokens: event.outputTokens,
      cacheReadTokens: event.cacheReadTokens,
      cacheWriteTokens: event.cacheWriteTokens,
      totalTokens: event.totalTokens,
      userText: event.userText,
      assistantText: event.assistantText,
    );
  }

  Future<void> refresh() async {
    loading = true;
    _notify();
    try {
      await _prepare();
      final entries = await catalog.scan();
      final builtins = await _builtinManifests();
      _entries = entries;
      _builtins = builtins;
      _labelsLocale = locale;
      final installedIds = {for (final entry in entries) entry.id};

      final installedList = <PluginSummary>[];
      for (final entry in entries) {
        final bundled = builtins.where((m) => m.id == entry.id).firstOrNull;
        final version = await catalog.installedVersion(entry.id);
        final update = await _updateVersionFor(
          id: entry.id,
          bundled: bundled,
          version: version,
        );
        installedList.add(
          PluginSummary.fromEntry(
            entry,
            root: _directory!,
            enabled: await catalog.isEnabled(entry.id),
            availableBuiltin: bundled != null,
            locale: locale,
            version: version,
            updateVersion: update,
            // An edit matters even without an update now: the list has to say
            // the running code is no longer what was installed. A successful
            // reload acknowledges the current copy until the next edit.
            modified:
                !_reloaded.contains(entry.id) &&
                await catalog.isModified(entry.id),
          ),
        );
      }
      final availableList = <PluginSummary>[
        for (final manifest in builtins)
          if (!installedIds.contains(manifest.id))
            PluginSummary.fromBuiltin(
              manifest,
              root: _directory!,
              locale: locale,
            ),
      ];
      installed = installedList;
      // Rows are the peer's view of what *exists*: a row is written on install
      // and when a record detail changes, never for a folder write. A plugin's
      // files ride the file plane (protocol 16), so a folder edit needs no row
      // at all — and a row rewritten with fresh stamps would never agree with
      // the peer again (see `_publishRow`).
      for (final summary in installedList) {
        if (!summary.enabled || summary.broken) continue;
        await _publishRow(summary);
      }
      selectionActions = [
        for (final summary in installedList)
          if (summary.enabled && summary.slots.contains('selection.actions'))
            summary,
      ];
      available = availableList;
      await _refreshUsageRecipients();
      await _warmThemePlugins(installedList);
      _listenToGenerationEvents();
      error = null;
    } catch (failure) {
      error = '$failure';
    } finally {
      loading = false;
      _notify();
    }
  }

  /// Re-reads the folders after a sync session wrote rows or landed folders
  /// (`_wireSyncReloaders`).
  ///
  /// A record that arrived or went is a list change, which [refresh] answers.
  /// [landedFolders] are the folders a session installed, and those are a
  /// different fact: a runtime keeps the document it loaded, so a page running
  /// one of them is dropped here instead of left showing code the folder no
  /// longer holds. Nothing else is dropped — a folder this device's own tools
  /// wrote is the "已改过 / 重新加载" case, where the user decides when the
  /// running page takes the new copy.
  Future<void> reloadAfterExternalChange([
    Set<String> landedFolders = const {},
  ]) async {
    for (final id in landedFolders) {
      await _invalidateRuntime(id);
    }
    await refresh();
  }

  /// Relabels the lists in [tag] without reading the folder again.
  ///
  /// A summary's name is a string baked when the list was resolved, so a
  /// language switch only reaches it through another pass. The scan and the
  /// bundled manifests are kept for this, which makes the pass synchronous: the
  /// shell runs it from a settings notification and the panels simply rebuild
  /// with the new labels — no disk read, no flash of the old language.
  void applyLocale(String tag) {
    if (tag.isEmpty) return;
    locale = tag;
    if (tag == _labelsLocale) return;
    _labelsLocale = tag;
    final manifests = <String, PluginManifest>{
      for (final manifest in _builtins) manifest.id: manifest,
      for (final entry in _entries)
        if (entry.manifest != null) entry.id: entry.manifest!,
    };
    if (manifests.isEmpty) return;
    installed = [
      for (final summary in installed)
        _relabeled(summary, manifests[summary.id]),
    ];
    // The selection toolbar and the usage recipients hold the same objects; they
    // are rebuilt from the relabelled list so a right-click menu follows the
    // language too.
    selectionActions = [
      for (final summary in installed)
        if (summary.enabled && summary.slots.contains('selection.actions'))
          summary,
    ];
    final directory = _directory;
    if (directory != null) {
      available = [
        for (final manifest in _builtins)
          if (!installed.any((summary) => summary.id == manifest.id))
            PluginSummary.fromBuiltin(
              manifest,
              root: directory,
              locale: locale,
            ),
      ];
    }
    _notify();
  }

  PluginSummary _relabeled(PluginSummary summary, PluginManifest? manifest) {
    if (manifest == null) return summary;
    return summary.copyWith(
      name: manifest.displayName(locale),
      description: manifest.displayDescription(locale),
    );
  }

  /// The version to offer as an update, or null when there is nothing to do.
  ///
  /// Two questions, one answer. Is the package's version newer — and does the
  /// package still ship the files this device has? The second is the one that
  /// catches a sample edited without a version bump: the case where both sides
  /// read `0.3.0`, the app concluded "already latest", and a machine kept running
  /// the old `main.js` forever (round A11d's `pendingUser` never arrived). It
  /// compares the package's tree hash with what is on disk, so an untouched
  /// plugin never offers anything, and an edited copy offers the package back —
  /// through the existing all-or-nothing update, which moves the user's files to
  /// the recycle bin instead of overwriting them silently.
  ///
  /// The hash question is only ever asked about a copy the *package* wrote:
  /// `source == 'builtin'` with a recorded `bundledCodeHash`. A folder import
  /// that reuses a bundled id is the user's code at their version — offering
  /// them the package would be an "update" that can even go backwards, and
  /// accepting it would replace code this app never wrote. A record from before
  /// the field existed falls back to the version comparison, which is the safe
  /// direction.
  Future<String?> _updateVersionFor({
    required String id,
    required PluginManifest? bundled,
    required String? version,
  }) async {
    if (bundled == null) return null;
    if (_isNewer(bundled.version, version)) return bundled.version;
    final record = await catalog.installRecord(id);
    if (record == null ||
        record.source != 'builtin' ||
        record.bundledCodeHash == null) {
      return null;
    }
    final packaged = await catalog.builtinCodeHash(id);
    if (packaged == null) return null;
    final onDisk = await catalog.installedCodeHash(id);
    if (onDisk == null) return null;
    return packaged == onDisk ? null : bundled.version;
  }

  /// True when [available] is a strictly newer version than [installed].
  ///
  /// Numeric comparison per dotted segment, so `0.10.0` beats `0.9.0` (string
  /// comparison would not). A missing or unparseable side means "no update":
  /// claiming one would offer the user a change that does not exist.
  static bool _isNewer(String? available, String? installed) {
    if (available == null || installed == null) return false;
    final a = available.split('.').map(int.tryParse).toList();
    final b = installed.split('.').map(int.tryParse).toList();
    if (a.any((part) => part == null) || b.any((part) => part == null)) {
      return false;
    }
    for (var i = 0; i < a.length || i < b.length; i++) {
      final left = i < a.length ? a[i]! : 0;
      final right = i < b.length ? b[i]! : 0;
      if (left != right) return left > right;
    }
    return false;
  }

  /// Applies the bundled version of [summary], replacing what is installed.
  ///
  /// A copy the package did not write is staged into the recycle bin by the
  /// catalog; the entry is what the bin page lists, so nothing is returned here.
  /// The caller has already asked the user when [PluginSummary.modified]; this
  /// method does not prompt.
  Future<void> update(PluginSummary summary) async {
    await _prepare();
    _reloaded.remove(summary.id);
    await _client?.stop(summary.id);
    // A new version submits its own theme; the old submission described a
    // plugin that is no longer installed.
    _themeStore.remove(summary.id);
    _themeRevision++;
    notifyListeners();
    await catalog.updateBuiltin(summary.id);
    await refresh();
    final refreshed = installed.where((entry) => entry.id == summary.id);
    if (refreshed.isNotEmpty) {
      await writeSyncRow?.call(summary.id, null);
    }
    await _publishRow(summary);
  }

  Future<void> install(PluginSummary summary) async {
    await _prepare();
    if (summary.availableBuiltin) {
      await catalog.installBuiltin(summary.id);
    }
    await _afterInstall(summary.id);
  }

  /// Installs a plugin folder that is ready to be copied in: the user's picked
  /// directory, or an unpacked archive in import staging.
  ///
  /// The catalog replaces any copy of the same id all-or-nothing: `data/` stays
  /// where it is and an edited copy moves into the recycle bin (U-Versioning B).
  /// The caller has already validated the folder and asked for consent; [source]
  /// is what the install record keeps (`folder`, `zip`).
  Future<void> installFromDirectory(
    Directory folder, {
    required String source,
  }) async {
    await _prepare();
    final manifest = await catalog.install(folder, source: source);
    await _afterInstall(manifest.id);
  }

  /// A scratch folder beside the plugins, invisible to `scan()` because of its
  /// dot prefix. The caller deletes it when the import ends, whatever the
  /// outcome.
  ///
  /// Stale staging from a killed import is swept here: a crash must not leave an
  /// extracted tree (up to 128 MB) behind forever, and an hour is old enough
  /// that no live import can own it.
  Future<Directory> createImportStaging() async {
    await _prepare();
    final root = catalog.directory;
    await root.create(recursive: true);
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      if (!p.basename(entity.path).startsWith('.import-')) continue;
      final modified = (await entity.stat()).modified;
      if (DateTime.now().difference(modified) < const Duration(hours: 1)) {
        continue;
      }
      try {
        await entity.delete(recursive: true);
      } catch (error) {
        debugPrint('plugin import: stale staging kept: $error');
      }
    }
    return root.createTemp('.import-');
  }

  /// What an import needs to know about an id that may already be installed:
  /// the manifest to compare capabilities against, and whether the user edited
  /// the copy on disk. Null when the id is not installed.
  Future<({PluginManifest manifest, bool modified})?> installedCopy(
    String id,
  ) async {
    await _prepare();
    final manifest = (await catalog.read(id))?.manifest;
    if (manifest == null) return null;
    return (manifest: manifest, modified: await catalog.isModified(id));
  }

  /// After an install: stop the old page before its files are replaced, then
  /// re-read the list and tell a peer this plugin exists.
  Future<void> _afterInstall(String id) async {
    _reloaded.remove(id);
    await _invalidateRuntime(id);
    await refresh();
    final published = installed.where((entry) => entry.id == id);
    if (published.isNotEmpty) await _publishRow(published.first);
  }

  /// Drops the page and its submitted colours, then tells the UI to redraw.
  ///
  /// Used whenever the code behind a page changed: a runtime keeps the document
  /// it loaded, so replacing files without this leaves the old code running.
  Future<void> _invalidateRuntime(String id) async {
    await _stopRuntime(id);
    _themeStore.remove(id);
    _themeRevision++;
    if (!_disposed) notifyListeners();
  }

  Future<void> _stopRuntime(String id) async {
    await _client?.stop(id);
    onRuntimeStopped?.call(id);
  }

  /// Replaces the running page with the code on disk.
  Future<void> reloadCode(String id) async {
    await _prepare();
    // Close first: replacing a document under a visible panel would show a
    // frame of mixed old/new state, and the user asked for the new copy.
    closePanel?.call(id);
    await _invalidateRuntime(id);
    _reloaded.add(id);
    await refresh();
  }

  /// Marks a plugin's on-disk code as changed without hashing the folder again.
  ///
  /// The file tools call this after a successful write under `/plugins/<id>/`;
  /// the next [refresh] confirms it with [PluginCatalog.isModified].
  void markCodeChanged(String id) {
    _reloaded.remove(id);
    final index = installed.indexWhere((entry) => entry.id == id);
    if (index < 0 || installed[index].modified) return;
    final updated = List<PluginSummary>.of(installed);
    updated[index] = updated[index].copyWith(modified: true);
    installed = updated;
    if (!_disposed) notifyListeners();
  }

  Future<void> setEnabled(PluginSummary summary, bool enabled) async {
    await _prepare();
    await catalog.setEnabled(summary.id, enabled);
    if (!enabled) {
      await _client?.stop(summary.id);
      // Its colours go with it: the next frame is the app's own again.
      _themeStore.remove(summary.id);
      _themeRevision++;
      notifyListeners();
    }
    await refresh();
  }

  Future<void> remove(PluginSummary summary, {bool keepData = true}) async {
    await _prepare();
    await _client?.stop(summary.id);
    _themeStore.remove(summary.id);
    _themeRevision++;
    await catalog.remove(summary.id, keepData: keepData);
    notifyListeners();
    await refresh();
    await writeSyncRow?.call(summary.id, null);
  }

  /// The row a peer reads, built from what is on disk right now: the manifest
  /// for its identity. Written on install, and once per refresh for an enabled
  /// plugin so a detail that changed under the app reaches the peer.
  ///
  /// Nothing in this row describes the folder: a plugin's files ride the file
  /// plane (protocol 16), so a folder write is not a row change and a row is a
  /// plain row again — no `dirHash`, no digest composed with one.
  ///
  /// **An unchanged plugin is not republished.** The row's digest *is* the
  /// agreement a peer's checkpoint holds, and both of its clocks used to be
  /// `DateTime.now()`: a rewrite on every launch moved the digest for a plugin
  /// nobody touched, so every session planned a send, and the "the other side
  /// edited it" reading beat a deletion on both sides. The record's own
  /// `installedAt` is identity and is kept; `updatedAt` moves only on the write
  /// this method actually makes, which is now only when the record changed.
  Future<void> _publishRow(
    PluginSummary summary, {
    PluginManifest? manifest,
  }) async {
    final sink = writeSyncRow;
    if (sink == null) return;
    final resolved = manifest ?? (await catalog.read(summary.id))?.manifest;
    if (resolved == null) return;
    final record = <String, Object?>{
      'id': summary.id,
      'version': resolved.version,
      'api': '${resolved.api}',
      'enabled': summary.enabled,
    };
    final existing = await readSyncRow?.call(summary.id);
    if (existing != null && _sameRecord(existing, record)) return;
    final installedAt = existing?['installedAt'];
    await sink(summary.id, {
      ...record,
      'installedAt': installedAt is String
          ? installedAt
          : DateTime.now().toUtc().toIso8601String(),
      'updatedAt': DateTime.now().toUtc().toIso8601String(),
    });
  }

  /// Whether [existing] already says everything [record] would write — the
  /// fields that describe the plugin, never the stamps.
  static bool _sameRecord(
    Map<String, Object?> existing,
    Map<String, Object?> record,
  ) {
    for (final key in record.keys) {
      if (existing[key] != record[key]) return false;
    }
    return true;
  }

  /// The plugin ids that contribute [slot], enabled only, in install order.
  ///
  /// Answers from the directory first: a user with no plugins never pays for
  /// the 575 KB kernel, and the composer stays cheap on every cold start.
  Future<List<String>> pluginsForSlot(String slot) async {
    await _ensureCatalog();
    final entries = await catalog.scan();
    final contributors = <String>[];
    for (final entry in entries) {
      final manifest = entry.manifest;
      if (manifest == null) continue;
      if (!manifest.slots.any((spec) => spec.slot == slot)) continue;
      if (!await catalog.isEnabled(entry.id)) continue;
      if (PluginSlotNames.sessionSlots.contains(slot) &&
          !manifest.has(PluginCapabilities.footer)) {
        continue;
      }
      contributors.add(entry.id);
    }
    if (contributors.isEmpty) return contributors;
    await _prepare();
    return contributors;
  }

  /// A failed prepare is not memoized: the next ask retries it, so a locked
  /// folder or a transient read failure does not disable plugins for the
  /// whole process.
  Future<void> _ensureCatalog() async {
    if (_directory != null) return;
    _directory = await directoryLoader();
    await _refreshUsageRecipients();
    _listenToGenerationEvents();
    // Slots read their cadence from `installed`; a session that never opens
    // Settings must still get it, or every footer renders once and freezes.
    await refresh();
  }

  /// Starts the page of every enabled theme plugin.
  ///
  /// A theme plugin contributes no slot and no panel, so nothing would ever ask
  /// for its document — and a plugin's entry only runs when its document loads.
  /// Without this its `applyTheme` would never be called and the plugin would
  /// install to no effect. The pool still bounds how many pages stay alive.
  Future<void> _warmThemePlugins(List<PluginSummary> list) async {
    final client = _client;
    if (client == null) return;
    for (final summary in list) {
      if (!summary.enabled || summary.broken) continue;
      if (!summary.capabilities.contains(PluginCapabilities.theme)) continue;
      try {
        await client.prepare(summary.id);
      } catch (error) {
        debugPrint('plugin ${summary.id}: theme start failed: $error');
      }
    }
  }

  /// Recomputes which plugins asked for usage events. Also the moment the
  /// subscriber is installed: the event stream is broadcast, so a listener that
  /// only appears after the user opens Settings would miss this session.
  Future<void> _refreshUsageRecipients() async {
    final entries = await catalog.scan();
    final usage = <String>[];
    final content = <String>{};
    for (final entry in entries) {
      final manifest = entry.manifest;
      if (manifest == null ||
          !manifest.has(PluginCapabilities.events) ||
          !manifest.has(PluginCapabilities.usage) ||
          !await catalog.isEnabled(entry.id)) {
        continue;
      }
      usage.add(entry.id);
      if (manifest.has(PluginCapabilities.chatRead)) content.add(entry.id);
    }
    _usageRecipients = usage;
    _contentRecipients = content;
  }

  Future<void> _prepare() {
    final existing = _preparing;
    if (existing != null) return existing;
    final attempt = _prepareOnce().catchError((Object error) {
      _preparing = null;
      throw error;
    });
    _preparing = attempt;
    return attempt;
  }

  /// The exact bytes of a bundled asset.
  ///
  /// `ByteData.buffer.asUint8List()` ignores the view's offset, and a desktop
  /// asset bundle returns a view into a larger buffer — passing that to the
  /// wasm interpreter handed it misaligned bytes and the runtime crashed on
  /// first render, while every test (which reads the file) passed.
  @visibleForTesting
  static Uint8List assetBytes(ByteData data) =>
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);

  Future<void> _prepareOnce() async {
    _directory = await directoryLoader();
    // The page engine registry is the one owner of every plugin view now; a
    // surface tells it when one is on screen, and it tells this provider so the
    // pool can pin the page the user is looking at (round U-WebView-Host A).
    PluginPageEngines.instance.onVisibilityChanged = (key, open) {
      _client?.setPanelOpenInstance(key, open);
      // The page was loaded once and then only its visibility changed; showing
      // it is the moment its numbers have to be current.
      if (open) {
        unawaited(_client?.panelOpenedInstance(key));
      }
    };
    // The engine died under an open page. Its runtime — and with it the page's
    // context — is gone, so a call waiting on that page cannot be answered any
    // more: end it instead of keeping it for a page that is being rebuilt.
    PluginPageEngines.instance.onPageDropped = (key) {
      PluginToolReplies.instance.cancelPage(
        pluginId: key.pluginId,
        conversationId: key.conversationId,
        reason: 'the page crashed',
      );
      _client?.stopInstance(key);
    };
    // Round A11k: the four surfaces no longer stop or cancel anything
    // themselves. They release their reference, and the page lives exactly as
    // long as some surface still holds one.
    PluginPages.instance.bind(
      cancelWaits: (key, reason) => PluginToolReplies.instance.cancelPage(
        pluginId: key.pluginId,
        conversationId: key.conversationId,
        reason: reason,
      ),
      unmount: (key) => PluginPageEngines.instance.unmount(key),
      stop: (key) async {
        final client = _client;
        if (client == null) return;
        await client.stopInstance(key);
        if (kDebugMode) PluginPages.instance.assertNoOrphans(client.liveKeys);
      },
    );
    DesktopSidePanelController.instance.onPluginTabClosed = (tab) {
      unawaited(
        PluginPages.instance.release(
          tab.runtimeKey,
          PluginPageOwner.sidePanel,
          token: tab.id,
          reason: 'the page was closed',
        ),
      );
    };
    // Leaving the page (collapsing the panel, switching to another tab) drops
    // this surface's reference. The tab stays; the page comes back when the
    // surface does, unless a blocked call kept it alive meanwhile.
    DesktopSidePanelController.instance.onPluginPageLeft = (tab) {
      unawaited(
        PluginPages.instance.release(
          tab.runtimeKey,
          PluginPageOwner.sidePanel,
          token: tab.id,
          reason: 'the page was closed',
        ),
      );
    };
    PluginThemeStore.instance = _themeStore;
    // The theme scope pushes before this provider exists (it is part of the app
    // shell), so seed the map a newly composed document reads.
    if (PluginPageEngines.instance.themeTokens.isNotEmpty) {
      _themeTokens = PluginPageEngines.instance.themeTokens;
    }
    PluginPageEngines.instance.onThemeChanged = (tokens) {
      _themeTokens = tokens;
      final client = _client;
      if (client != null) unawaited(client.updateTheme(tokens));
    };
    _client = PluginWebClient(
      catalog: catalog,
      storeRoot: (pluginId) =>
          p.join(_directory!.path, pluginId, PluginCatalog.dataDirName),
      mountView: PluginPageEngines.instance.viewFor,
      // Drafts never enter the pool, so the registry that created their
      // throwaway engine is also the one that must forget it when the run ends.
      unmountView: PluginPageEngines.instance.unmount,
      complete: (pluginId, prompt, role) {
        final service = llm;
        if (service == null || role == null) return Future<String?>.value();
        return service.complete(
          pluginId: pluginId,
          roleId: role,
          prompt: prompt,
        );
      },
      openPanel: (pluginId) {
        final open = openPanel;
        if (open == null) return false;
        return open(pluginId);
      },
      // A plugin's own `cuplivo.log` reaches the console only if somebody
      // passes this; without it the sink was null and pages logged into a
      // hole exactly when they were failing.
      log: (pluginId, message) => debugPrint('plugin $pluginId: $message'),
      // The page writes its own copy; only the host knows which language the
      // app is showing, and it can change while a page is loaded.
      locale: () => localeOf?.call() ?? locale,
      themeTokens: () => _themeTokens,
      // One submission per plugin: whatever it last said, or a refusal with
      // the measured contrast, the field and the bounds.
      applyTheme: (pluginId, tokens) {
        final refusal = _themeStore.apply(pluginId, tokens);
        if (refusal == null) {
          _themeRevision++;
          notifyListeners();
        }
        return refusal;
      },
      invalidateSlot: _invalidateSlot,
    );
  }

  /// The samples shipped with the app, read from `builtin/index.json` so the
  /// list can show them before they are installed.
  Future<List<PluginManifest>> _builtinManifests() async {
    final manifests = <PluginManifest>[];
    try {
      final raw = await _assets(PluginCatalog.builtinIndexAsset);
      final decoded = jsonDecode(utf8.decode(assetBytes(raw)));
      if (decoded is! Map || decoded['plugins'] is! List) return manifests;
      for (final entry in decoded['plugins'] as List) {
        if (entry is! Map || entry['id'] is! String) continue;
        final id = entry['id'] as String;
        try {
          final bytes = await _assets(
            '${PluginCatalog.builtinRoot}$id/${PluginCatalog.manifestName}',
          );
          final manifest = jsonDecode(utf8.decode(assetBytes(bytes)));
          if (manifest is! Map) continue;
          manifests.add(
            PluginManifest.fromJson(manifest.cast<String, dynamic>()),
          );
        } on FormatException {
          // A sample that stopped being valid is skipped here; installing it
          // still fails loudly through installBuiltin.
        }
      }
    } catch (_) {
      // No samples bundled, or one asset missing (`rootBundle` reports a
      // missing asset as an Error, not an Exception): the list simply has
      // none instead of losing the installed plugins too.
    }
    return manifests;
  }

  @override
  void dispose() {
    _disposed = true;
    // The engine registry outlives this provider (it is a process-wide
    // singleton); callbacks into a disposed provider would reach a disposed
    // client. The next provider binds its own when it prepares.
    PluginPageEngines.instance.onVisibilityChanged = null;
    PluginPageEngines.instance.onPageDropped = null;
    PluginPageEngines.instance.onThemeChanged = null;
    if (identical(PluginThemeStore.instance, _themeStore)) {
      PluginThemeStore.instance = null;
    }
    _eventsSub?.cancel();
    _client?.dispose();
    super.dispose();
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }
}
