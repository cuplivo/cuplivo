import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import '../../utils/sandbox_path_resolver.dart';
import '../database/business_preferences.dart';
import '../database/business_data.dart'
    show businessJsonWorkerThreshold, needsBusinessJsonWorker;
import '../models/assistant.dart';
import '../models/assistant_copy_options.dart';
import '../models/assistant_regex.dart';
import '../models/preset_message.dart';
import '../services/chat/chat_service.dart';
import '../services/recycle/recycle_service.dart';
import '../services/assistant_copy_service.dart';
import '../../l10n/app_localizations.dart';
import '../../utils/avatar_cache.dart';
import '../../utils/app_directories.dart';

class AssistantProvider extends ChangeNotifier {
  static const String _assistantsKey = 'assistants_v1';
  static const String _currentAssistantKey = 'current_assistant_id_v1';
  static const String _harnessAutoOpenKey = 'harness_auto_open_assistant_id_v1';
  static const String _orphanedAssistantKey =
      'orphaned_conversations_assistant_id_v1';

  final BusinessPreferences preferences;
  final List<Assistant> _assistants = <Assistant>[];
  String? _currentAssistantId;

  /// The one assistant Cuplivo opens at launch instead of the chat list.
  ///
  /// A device preference about *where this device starts*, not part of the
  /// assistant: it is stored separately from the assistant rows, validated
  /// against them at load, and cleared when the row it names is deleted.
  String? _harnessAutoOpenId;
  String? _orphanedAssistantId;
  final ChatService? chatService;
  bool _isLoaded = false;

  List<Assistant> get assistants => List.unmodifiable(_assistants);

  /// Assistants that can own a conversation: everything except the remote
  /// host pointers (a DeepSeek Harness, a coding-agent host), which the app
  /// opens as their own surface instead of chatting with.
  List<Assistant> get chatAssistants =>
      List.unmodifiable(_assistants.where((a) => !a.isRemoteAgentHost));

  Assistant? get _firstChatAssistant =>
      _assistants.where((a) => !a.isRemoteAgentHost).firstOrNull;

  String? get currentAssistantId => currentAssistant?.id;
  Assistant? get currentAssistant {
    final idx = _assistants.indexWhere((a) => a.id == _currentAssistantId);
    if (idx != -1 && !_assistants[idx].isRemoteAgentHost) {
      return _assistants[idx];
    }
    // A remote host pointer is never the "current" chat assistant. Falling
    // back to the first local one keeps every chat surface with a usable
    // owner; the list is only fully pointer-free in deliberate arrangements,
    // and then the first pointer still has a name and avatar to show.
    return _firstChatAssistant ?? _assistants.firstOrNull;
  }

  bool get currentSearchEnabled => currentAssistant?.searchEnabled ?? false;

  /// The assistant chosen to open at launch, or `null` when the launch should
  /// land on the chat list.
  ///
  /// Reads through the live list every time: a stale id (deleted on another
  /// device, or a row that is no longer a configured Harness) must never
  /// become a route.
  String? get harnessAutoOpenAssistantId {
    final id = _harnessAutoOpenId;
    if (id == null) return null;
    final assistant = getById(id);
    return assistant != null &&
            assistant.isDeepSeekHarness &&
            assistant.hasHarnessConnection
        ? id
        : null;
  }

  /// The chosen assistant as a value, for the launch path that needs its
  /// connection state rather than only its id.
  Assistant? get harnessAutoOpenAssistant {
    final id = harnessAutoOpenAssistantId;
    return id == null ? null : getById(id);
  }

  /// Chooses which assistant opens at launch. [assistantId] must name a
  /// configured DeepSeek Harness; `null` clears the choice.
  ///
  /// The choice is exclusive by construction: one id, replacing the previous
  /// one. A value that cannot be a launch target is ignored rather than
  /// throwing at a switch the UI only shows for a valid target.
  Future<void> setHarnessAutoOpen(String? assistantId) async {
    if (!_isLoaded) await loaded;
    String? next;
    if (assistantId != null) {
      final target = getById(assistantId);
      if (target == null ||
          !target.isDeepSeekHarness ||
          !target.hasHarnessConnection) {
        return;
      }
      next = target.id;
    }
    if (_harnessAutoOpenId == next) return;
    _harnessAutoOpenId = next;
    if (next == null) {
      await preferences.remove(_harnessAutoOpenKey);
    } else {
      await preferences.setString(_harnessAutoOpenKey, next);
    }
    notifyListeners();
  }

  AssistantProvider({required this.preferences, this.chatService}) {
    loaded = _load();
  }

  late final Future<void> loaded;

  /// Whether the first read has finished, for callers that need to know before
  /// it does rather than await it — the proactive-care code decides whether a
  /// letter has an owner to deliver to, and asking `currentAssistant` before
  /// the read would answer with the *first* assistant instead of the chosen one.
  bool get isLoaded => _isLoaded;

  /// Re-reads assistants after sync wrote business rows outside this
  /// provider's own write path (ADR-0003 apply → reload).
  Future<void> reloadAfterExternalChange() async {
    await _load();
    notifyListeners();
  }

  Future<void> _load() async {
    if (!preferences.isLoaded) {
      await preferences.load();
    }
    final raw = preferences.getString(_assistantsKey);
    if (raw != null && raw.isNotEmpty) {
      final decoded = raw.length >= businessJsonWorkerThreshold
          ? await compute(_decodeAssistants, raw)
          : _decodeAssistants(raw);
      _assistants
        ..clear()
        ..addAll(decoded);
      // Fix any sandboxed local paths (avatars/backgrounds) imported from other platforms
      bool changed = false;
      for (int i = 0; i < _assistants.length; i++) {
        final a = _assistants[i];
        String? av = a.avatar;
        String? bg = a.background;
        var itemChanged = false;
        if (av != null &&
            av.isNotEmpty &&
            (av.startsWith('/') || av.contains(':')) &&
            !av.startsWith('http')) {
          // Canonicalize legacy absolute paths into kelivo-file URIs (the
          // portable stored form); an already-canonical URI stays as-is.
          final fixed = SandboxPathResolver.canonicalStorage(av);
          if (fixed != av) {
            av = fixed;
            changed = true;
            itemChanged = true;
          }
        }
        if (bg != null &&
            bg.isNotEmpty &&
            (bg.startsWith('/') || bg.contains(':')) &&
            !bg.startsWith('http')) {
          final fixedBg = SandboxPathResolver.canonicalStorage(bg);
          if (fixedBg != bg) {
            bg = fixedBg;
            changed = true;
            itemChanged = true;
          }
        }
        if (itemChanged) {
          _assistants[i] = a.copyWith(avatar: av, background: bg);
        }
      }
      if (changed) {
        try {
          await _persist();
        } catch (_) {}
      }
    }
    // Do not create defaults here because localization is not available.
    // Defaults will be ensured later via ensureDefaults(context).
    // Restore current assistant if present
    final savedValue = preferences.get(_currentAssistantKey);
    final savedId = savedValue is String ? savedValue : null;
    final savedAssistant = savedId == null ? null : getById(savedId);
    if (savedAssistant != null && !savedAssistant.isRemoteAgentHost) {
      _currentAssistantId = savedId;
    } else {
      _currentAssistantId =
          _firstChatAssistant?.id ?? _assistants.firstOrNull?.id;
    }
    await _ensureOrphanedAssistant();
    if (_currentAssistantId != null && savedValue != _currentAssistantId) {
      await preferences.setString(_currentAssistantKey, _currentAssistantId!);
    }
    // A launch choice restored from a backup names an assistant by id. The id
    // is only meaningful in the list that arrived with it; a deleted or
    // non-Harness or unconfigured row (or a sync apply that dropped it)
    // clears the choice
    // instead of leaving a route to nowhere.
    final autoValue = preferences.get(_harnessAutoOpenKey);
    final autoId = autoValue is String ? autoValue : null;
    final autoAssistant = autoId == null ? null : getById(autoId);
    if (autoAssistant != null &&
        autoAssistant.isDeepSeekHarness &&
        autoAssistant.hasHarnessConnection) {
      _harnessAutoOpenId = autoAssistant.id;
    } else {
      _harnessAutoOpenId = null;
      if (autoId != null) await preferences.remove(_harnessAutoOpenKey);
    }
    _isLoaded = true;
    notifyListeners();
  }

  Future<void> _ensureOrphanedAssistant() async {
    final savedValue = preferences.get(_orphanedAssistantKey);
    final savedId = savedValue is String ? savedValue : null;
    // Symmetric with the current-assistant restore above: a saved orphaned
    // id that names a remote host pointer is not adopted (it could never
    // own a conversation), so resolution falls to the first chat assistant.
    final saved = savedId == null ? null : getById(savedId);
    _orphanedAssistantId =
        (saved != null && !saved.isRemoteAgentHost ? saved.id : null) ??
        _firstChatAssistant?.id ??
        _assistants.firstOrNull?.id;
    if (_orphanedAssistantId != null && savedValue != _orphanedAssistantId) {
      await preferences.setString(_orphanedAssistantKey, _orphanedAssistantId!);
    }
  }

  static List<Assistant> _decodeAssistants(String raw) {
    // A decode failure is not an empty installation: ensureDefaults would
    // replace all saved assistant IDs if we swallowed it and returned [].
    final decoded = jsonDecode(raw) as List<dynamic>;
    return [
      for (final e in decoded)
        Assistant.fromJson((e as Map).cast<String, dynamic>()),
    ];
  }

  Assistant _defaultAssistant(AppLocalizations l10n) => Assistant(
    id: const Uuid().v4(),
    name: l10n.assistantProviderDefaultAssistantName,
    systemPrompt: '',
    temperature: null,
    topP: null,
    limitContextMessages: false,
  );

  // Ensure localized default assistants exist; call this after localization is ready.
  Future<void> ensureDefaults(dynamic context) async {
    await loaded;
    if (_assistants.isNotEmpty) return;
    final l10n = AppLocalizations.of(context)!;
    // 1) 默认助手
    _assistants.add(_defaultAssistant(l10n));
    // 2) 示例助手（带提示词模板）
    _assistants.add(
      Assistant(
        id: const Uuid().v4(),
        name: l10n.assistantProviderSampleAssistantName,
        systemPrompt: l10n.assistantProviderSampleAssistantSystemPrompt(
          '{model_name}',
        ),
        temperature: null,
        topP: null,
        limitContextMessages: false,
      ),
    );
    await _persist();
    // Set current assistant if not set
    if (_currentAssistantId == null && _assistants.isNotEmpty) {
      _currentAssistantId = _assistants.first.id;
      await preferences.setString(_currentAssistantKey, _currentAssistantId!);
    }
    notifyListeners();
  }

  String _buildCopyName(Assistant source, AppLocalizations? l10n) {
    final suffix = (l10n?.assistantSettingsCopySuffix ?? 'Copy').trim();
    final baseName = source.name.trim().isEmpty
        ? (l10n?.assistantProviderNewAssistantName ?? 'Assistant')
        : source.name.trim();
    final existingNames = _assistants.map((a) => a.name).toSet();

    String candidate = suffix.isEmpty ? baseName : '$baseName $suffix';
    int counter = 2;
    while (existingNames.contains(candidate)) {
      final counterSuffix = suffix.isEmpty ? '$counter' : '$suffix $counter';
      candidate = '$baseName $counterSuffix';
      counter++;
    }
    return candidate;
  }

  Future<String?> _duplicateLocalFile(
    String? rawPath, {
    required bool isAvatar,
    required String newId,
    required List<File> createdFiles,
  }) async {
    final raw = (rawPath ?? '').trim();
    if (raw.isEmpty) return rawPath;
    if (raw.startsWith('http') || raw.startsWith('data:')) return rawPath;
    final fixed = SandboxPathResolver.fix(raw);
    final src = File(fixed);
    if (!await src.exists()) return rawPath;

    final dir = isAvatar
        ? await AppDirectories.getAvatarsDirectory()
        : await AppDirectories.getImagesDirectory();
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    String ext = '';
    final dot = fixed.lastIndexOf('.');
    if (dot != -1 && dot < fixed.length - 1) {
      ext = fixed.substring(dot + 1).toLowerCase();
      if (ext.length > 6) ext = 'jpg';
    } else {
      ext = 'jpg';
    }
    final prefix = isAvatar ? 'assistant' : 'background';
    final dest = File(
      '${dir.path}/${prefix}_${newId}_${DateTime.now().millisecondsSinceEpoch}.$ext',
    );
    createdFiles.add(dest);
    await src.copy(dest.path);
    return SandboxPathResolver.canonicalStorage(dest.path);
  }

  Future<String?> _copyLocalAssetToManagedDirectory(
    String? rawPath, {
    required Future<Directory> Function() directoryAsync,
    required String filenamePrefix,
    required String id,
  }) async {
    final raw = (rawPath ?? '').trim();
    if (raw.isEmpty || raw.startsWith('http') || raw.startsWith('data:')) {
      return rawPath;
    }
    if (!(raw.startsWith('/') || raw.contains(':'))) return rawPath;

    final fixed = SandboxPathResolver.fix(raw);
    final src = File(fixed);
    if (!await src.exists()) return rawPath;

    final managedDir = await directoryAsync();
    final managedRoot = p.normalize(managedDir.absolute.path);
    final sourcePath = p.normalize(src.absolute.path);
    if (p.isWithin(managedRoot, sourcePath)) {
      return SandboxPathResolver.canonicalStorage(fixed);
    }

    if (!await managedDir.exists()) {
      await managedDir.create(recursive: true);
    }

    var ext = p.extension(fixed).toLowerCase();
    if (ext.isEmpty || ext.length > 7) ext = '.jpg';
    final safeId = id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final dest = File(
      p.join(
        managedDir.path,
        '${filenamePrefix}_${safeId}_${DateTime.now().millisecondsSinceEpoch}$ext',
      ),
    );
    await src.copy(dest.path);
    return SandboxPathResolver.canonicalStorage(dest.path);
  }

  Future<void> _deleteManagedFileIfOwned(
    String? rawPath, {
    required Future<Directory> Function() directoryAsync,
    required String? replacementPath,
  }) async {
    final raw = (rawPath ?? '').trim();
    if (raw.isEmpty) return;
    try {
      final dir = await directoryAsync();
      final root = p.normalize(dir.absolute.path);
      // The stored value may be a canonical kelivo-file URI or a legacy path.
      final targetFile = File(SandboxPathResolver.fix(raw));
      final target = p.normalize(targetFile.absolute.path);
      if (!p.isWithin(root, target)) return;
      if (replacementPath != null &&
          p.equals(
            target,
            p.normalize(
              File(SandboxPathResolver.fix(replacementPath)).absolute.path,
            ),
          )) {
        return;
      }
      if (await targetFile.exists()) {
        await targetFile.delete();
      }
    } catch (_) {}
  }

  static Future<String> _encodeAssistants(List<Assistant> assistants) async =>
      needsBusinessJsonWorker(assistants.map((a) => a.systemPrompt.length))
      ? compute(Assistant.encodeList, List<Assistant>.of(assistants))
      : Assistant.encodeList(assistants);

  Future<void> _persist({RecycleGroup? group}) =>
      preferences.runExclusiveMutation(() async {
        await preferences.setString(
          _assistantsKey,
          await _encodeAssistants(_assistants),
          // This write is where a deleted assistant's row goes: the list no
          // longer names it, so the write removes it — and the bin entry that
          // preserves it has to be part of the event the caller is performing,
          // not a stray line beside it.
          removalGroup: group,
        );
        await _ensureOrphanedAssistant();
      });

  Future<void> setCurrentAssistant(String id) async {
    await loaded;
    final assistant = getById(id);
    if (assistant == null) return;
    // Selecting a remote host pointer in the sidebar opens its own surface;
    // it does not change which assistant the chat belongs to.
    if (assistant.isRemoteAgentHost) return;
    if (_currentAssistantId == id) return;
    _currentAssistantId = id;
    notifyListeners();
    await preferences.setString(_currentAssistantKey, id);
  }

  Assistant? getById(String id) {
    final idx = _assistants.indexWhere((a) => a.id == id);
    if (idx == -1) return null;
    return _assistants[idx];
  }

  /// Resolves conversation ownership consistently for navigation and requests.
  /// Unbound conversations follow the selected assistant. A missing owner uses
  /// the saved recovery assistant without rewriting the stored owner. Its identity
  /// stays stable across selection changes, reordering, and restarts; only
  /// deleting that assistant assigns another existing assistant.
  Assistant? resolveConversationAssistant(String? assistantId) {
    if (assistantId == null) return currentAssistant;
    final direct = getById(assistantId);
    // A conversation never chats with a remote host pointer; fall through to
    // a local owner if one is somehow named (an old export, a sync from a
    // device that had a different arrangement).
    if (direct != null && !direct.isRemoteAgentHost) return direct;
    final orphaned = getById(_orphanedAssistantId ?? '');
    if (orphaned != null && !orphaned.isRemoteAgentHost) return orphaned;
    return _firstChatAssistant ?? _assistants.firstOrNull;
  }

  // Lightweight accessor so callers don't depend on Assistant.presetMessages symbol
  List<Map<String, String>> getPresetMessagesForAssistant(String? assistantId) {
    Assistant? a;
    if (assistantId != null) {
      a = getById(assistantId);
    } else {
      a = currentAssistant;
    }
    if (a == null) return const <Map<String, String>>[];
    return [
      for (final m in a.presetMessages) {'role': m.role, 'content': m.content},
    ];
  }

  Future<String> addAssistant({String? name, dynamic context}) async {
    final a = Assistant(
      id: const Uuid().v4(),
      name:
          (name ??
          (context != null
              ? AppLocalizations.of(context)!.assistantProviderNewAssistantName
              : 'New Assistant')),
      temperature: null,
      topP: null,
      limitContextMessages: false,
    );
    if (!_isLoaded) await loaded;
    _assistants.add(a);
    await _persist();
    notifyListeners();
    return a.id;
  }

  /// Creates the pointer to a remote DeepSeek Harness. It is not connected yet;
  /// its settings page sets [Assistant.harnessUrl] and proves the connection.
  Future<String> addHarnessAssistant({required String name}) async {
    final a = Assistant.harness(id: const Uuid().v4(), name: name.trim());
    _assistants.add(a);
    await _persist();
    notifyListeners();
    return a.id;
  }

  /// Creates the pointer to a Paseo daemon under [name]. It is not paired
  /// yet; its pairing page proves a connection before anything is stored
  /// (plan §6.1, symmetric with [addHarnessAssistant]).
  Future<String> addCodingAgentHostAssistant({required String name}) async {
    final a = Assistant.codingAgentHostAssistant(
      id: const Uuid().v4(),
      name: name.trim(),
    );
    _assistants.add(a);
    await _persist();
    notifyListeners();
    return a.id;
  }

  Future<String?> duplicateAssistant(
    String id, {
    AppLocalizations? l10n,
    AssistantCopyOptions options = const AssistantCopyOptions(),
  }) async {
    if (!_isLoaded) await loaded;
    final source = getById(id);
    if (source == null) return null;
    final newId = const Uuid().v4();
    final createdFiles = <File>[];
    var committed = false;
    try {
      final avatarCopy = await _duplicateLocalFile(
        source.avatar,
        isAvatar: true,
        newId: newId,
        createdFiles: createdFiles,
      );
      final backgroundCopy = await _duplicateLocalFile(
        source.background,
        isAvatar: false,
        newId: newId,
        createdFiles: createdFiles,
      );
      return await preferences.runExclusiveMutation(() async {
        final index = _assistants.indexWhere((a) => a.id == id);
        if (index == -1) return null;
        final copy = source.copyWith(
          id: newId,
          name: _buildCopyName(source, l10n),
          avatar: avatarCopy,
          background: backgroundCopy,
          mcpServerIds: options.mcp
              ? List<String>.of(source.mcpServerIds)
              : const [],
          allowConversationMcp: options.mcp && source.allowConversationMcp,
          localToolIds: options.tools
              ? List<String>.of(source.localToolIds)
              : const [],
          searchEnabled: options.tools && source.searchEnabled,
          defaultWorkspaceId: options.workspace
              ? source.defaultWorkspaceId
              : null,
          clearDefaultWorkspaceId: !options.workspace,
          defaultWorkspaceSetup: options.workspace
              ? null
              : DefaultWorkspaceSetup.automatic,
          skillIds: !options.skills
              ? const []
              : source.skillIds == null
              ? null
              : List<String>.of(source.skillIds!),
          healthDataTypeIds: options.tools
              ? List<String>.of(source.healthDataTypeIds)
              : const [],
          customHeaders: source.customHeaders
              .map((e) => Map<String, String>.from(e))
              .toList(),
          customBody: source.customBody
              .map((e) => Map<String, String>.from(e))
              .toList(),
          presetMessages: source.presetMessages
              .map((m) => PresetMessage(role: m.role, content: m.content))
              .toList(),
          regexRules: !options.regexRules
              ? const []
              : source.regexRules
                    .map(
                      (r) => AssistantRegex(
                        id: const Uuid().v4(),
                        name: r.name,
                        pattern: r.pattern,
                        replacement: r.replacement,
                        scopes: List<AssistantRegexScope>.of(r.scopes),
                        visualOnly: r.visualOnly,
                        replaceOnly: r.replaceOnly,
                        enabled: r.enabled,
                      ),
                    )
                    .toList(),
        );

        final assistants = List<Assistant>.of(_assistants)
          ..insert(index + 1, copy);
        final updates = AssistantCopyService(
          preferences,
        ).relatedUpdates(sourceId: id, targetId: newId, options: options);
        await preferences.setMany({
          _assistantsKey: await _encodeAssistants(assistants),
          ...updates,
        });
        committed = true;
        // Keep edits made while SQLite was committing. Their queued persistence
        // reads the live list after this insertion, so it also retains the copy.
        final currentIndex = _assistants.indexWhere((a) => a.id == id);
        _assistants.insert(
          currentIndex == -1 ? _assistants.length : currentIndex + 1,
          copy,
        );
        notifyListeners();
        return copy.id;
      });
    } finally {
      if (!committed) {
        for (final file in createdFiles) {
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {}
        }
      }
    }
  }

  Future<void> clearModelSelectionsForProvider(
    String providerKey, {
    String? modelId,
  }) async {
    await loaded;
    for (final assistant in assistants) {
      if (assistant.chatModelProvider == providerKey &&
          (modelId == null || assistant.chatModelId == modelId)) {
        await updateAssistant(assistant.copyWith(clearChatModel: true));
      }
      // The delegation model follows the same rule a stored chat model does:
      // left behind, it would point a child at a provider that no longer
      // exists, and the delegation would fail instead of falling back to the
      // conversation's own model.
      if (assistant.subagentModelProvider == providerKey &&
          (modelId == null || assistant.subagentModelId == modelId)) {
        await updateAssistant(
          assistant.copyWith(
            clearSubagentModelProvider: true,
            clearSubagentModelId: true,
          ),
        );
      }
    }
    await chatService?.clearConversationModelOverrides(
      providerKey: providerKey,
      modelId: modelId,
    );
  }

  /// Publish a prompt only after its write succeeds. Other settings may change
  /// while the worker is encoding the list; merge into the live assistant so
  /// their queued writes observe both edits.
  Future<void> setSystemPrompt(String id, String text) async {
    if (!_isLoaded) await loaded;
    await preferences.runExclusiveMutation(() async {
      final index = _assistants.indexWhere((a) => a.id == id);
      if (index < 0) return;
      final original = _assistants[index];
      final toSave = List<Assistant>.of(_assistants)
        ..[index] = original.copyWith(systemPrompt: text);
      await preferences.setString(
        _assistantsKey,
        await _encodeAssistants(toSave),
      );

      final currentIndex = _assistants.indexWhere((a) => a.id == id);
      if (currentIndex < 0) return;
      final current = _assistants[currentIndex];
      if (current.systemPromptRevision == original.systemPromptRevision &&
          current.systemPrompt != text) {
        _assistants[currentIndex] = current.copyWith(
          systemPrompt: text,
          systemPromptRevision: current.systemPromptRevision + 1,
        );
        notifyListeners();
      }
    });
  }

  Future<void> updateAssistant(Assistant updated) async {
    if (!_isLoaded) await loaded;
    final idx = _assistants.indexWhere((a) => a.id == updated.id);
    if (idx == -1) return;

    var next = updated;

    try {
      final prev = _assistants[idx];
      final raw = (updated.avatar ?? '').trim();
      final prevRaw = (prev.avatar ?? '').trim();
      final changed = raw != prevRaw;

      if (changed) {
        final avatarPath = await _copyLocalAssetToManagedDirectory(
          raw,
          directoryAsync: AppDirectories.getAvatarsDirectory,
          filenamePrefix: 'assistant',
          id: updated.id,
        );
        if (avatarPath != updated.avatar) {
          await _deleteManagedFileIfOwned(
            prevRaw,
            directoryAsync: AppDirectories.getAvatarsDirectory,
            replacementPath: avatarPath,
          );
          next = updated.copyWith(avatar: avatarPath);
        } else if (raw.isEmpty) {
          await _deleteManagedFileIfOwned(
            prevRaw,
            directoryAsync: AppDirectories.getAvatarsDirectory,
            replacementPath: null,
          );
        }
      }

      // Prefetch URL avatar to allow offline display later
      if (changed && raw.startsWith('http')) {
        try {
          await AvatarCache.getPath(raw);
        } catch (_) {}
      }

      // Handle background persistence similar to avatar, but under images/
      final bgRaw = (updated.background ?? '').trim();
      final prevBgRaw = (prev.background ?? '').trim();
      final bgChanged = bgRaw != prevBgRaw;
      if (bgChanged) {
        final backgroundPath = await _copyLocalAssetToManagedDirectory(
          bgRaw,
          directoryAsync: AppDirectories.getImagesDirectory,
          filenamePrefix: 'background',
          id: updated.id,
        );
        if (backgroundPath != updated.background) {
          await _deleteManagedFileIfOwned(
            prevBgRaw,
            directoryAsync: AppDirectories.getImagesDirectory,
            replacementPath: backgroundPath,
          );
          next = next.copyWith(background: backgroundPath);
        } else if (bgRaw.isEmpty) {
          await _deleteManagedFileIfOwned(
            prevBgRaw,
            directoryAsync: AppDirectories.getImagesDirectory,
            replacementPath: null,
          );
        }
      }
    } catch (_) {
      // On any failure, fall back to the provided value unchanged.
    }

    // A chooser or an asset copy can complete after a prompt edit (or after
    // reordering assistants). Apply settings to the original ID and preserve
    // a prompt newer than the snapshot the caller was editing.
    final currentIndex = _assistants.indexWhere((a) => a.id == updated.id);
    if (currentIndex < 0) return;
    final current = _assistants[currentIndex];
    if (next.systemPromptRevision != current.systemPromptRevision) {
      next = next.copyWith(
        systemPrompt: current.systemPrompt,
        systemPromptRevision: current.systemPromptRevision,
      );
    } else if (next.systemPrompt != current.systemPrompt) {
      next = next.copyWith(
        systemPromptRevision: current.systemPromptRevision + 1,
      );
    }
    _assistants[currentIndex] = next;
    await _persist();
    // Losing the connection leaves the launch choice pointing at a page that
    // cannot open. Drop it here, where the credential stops existing, rather
    // than trusting the launch path to skip it every time.
    if (_harnessAutoOpenId == next.id && !next.hasHarnessConnection) {
      _harnessAutoOpenId = null;
      await preferences.remove(_harnessAutoOpenKey);
    }
    notifyListeners();
    // Proactive care: flipping the master switch changes eligibility for
    // every owned conversation's schedule; the wiring in main.dart re-arms
    // (or cancels) their alarms.
    onAssistantUpdated?.call(next);
  }

  /// Fired after an assistant was persisted (post-avatar handling). Wired in
  /// main.dart where the ChatService is available.
  void Function(Assistant assistant)? onAssistantUpdated;

  /// Turns the external search switch on or off for one assistant.
  ///
  /// A group composer edits the member the panel is showing, which is not
  /// necessarily [currentAssistant], so the write names its target instead of
  /// reading the "current" one.
  Future<void> setSearchEnabled(String assistantId, bool enabled) async {
    if (!_isLoaded) await loaded;
    final a = getById(assistantId);
    if (a == null || a.searchEnabled == enabled) return;
    await updateAssistant(a.copyWith(searchEnabled: enabled));
  }

  /// The 1:1 target: the assistant the composer is currently on.
  Future<void> setSearchEnabledForCurrentAssistant(bool enabled) async {
    final a = currentAssistant;
    if (a == null) return;
    await setSearchEnabled(a.id, enabled);
  }

  Future<void> reorderAssistantRegex({
    required String assistantId,
    required int oldIndex,
    required int newIndex,
  }) async {
    final idx = _assistants.indexWhere((a) => a.id == assistantId);
    if (idx == -1) return;
    final list = List<AssistantRegex>.of(_assistants[idx].regexRules);
    if (oldIndex < 0 || oldIndex >= list.length) return;
    if (newIndex < 0 || newIndex >= list.length) return;
    final item = list.removeAt(oldIndex);
    list.insert(newIndex, item);
    _assistants[idx] = _assistants[idx].copyWith(regexRules: list);
    notifyListeners();
    await _persist();
  }

  Future<bool> deleteAssistant(String id) async {
    if (!_isLoaded) await loaded;
    final idx = _assistants.indexWhere((a) => a.id == id);
    if (idx == -1) return false;
    // Never leave the app without a local chat assistant: a remote host
    // pointer is not a fallback owner for the conversations a local one
    // takes. Deleting a pointer is always safe because this guardian keeps
    // a local one.
    if (!_assistants[idx].isRemoteAgentHost &&
        _assistants.where((a) => !a.isRemoteAgentHost).length <= 1) {
      return false;
    }

    // One deletion event: the assistant goes and so do its conversations. The
    // group is what lets the bin show them as the one act they were instead of N
    // unrelated "deleted" rows plus a stray assistant beside them.
    final group = RecycleGroup(
      id: const Uuid().v4().substring(0, 8),
      label: _assistants[idx].name,
    );
    await chatService?.deleteConversationsForAssistant(id, group: group);

    final removingCurrent = _assistants[idx].id == _currentAssistantId;
    _assistants.removeAt(idx);
    // A deleted assistant cannot be a delegation target any more, and a dead id
    // in somebody's selection would travel into every backup and sync forever.
    // The rule lives here, at the one place an assistant stops existing.
    for (var i = 0; i < _assistants.length; i++) {
      final other = _assistants[i];
      if (!other.subagentTargetIds.contains(id)) continue;
      _assistants[i] = other.copyWith(
        subagentTargetIds: <String>[
          for (final targetId in other.subagentTargetIds)
            if (targetId != id) targetId,
        ],
      );
    }
    if (removingCurrent) {
      _currentAssistantId =
          _firstChatAssistant?.id ?? _assistants.firstOrNull?.id;
    }
    // The assistant's own row is removed by this write, so it takes the same
    // group the conversations did.
    await _persist(group: group);
    if (_currentAssistantId != null) {
      await preferences.setString(_currentAssistantKey, _currentAssistantId!);
    } else {
      await preferences.remove(_currentAssistantKey);
    }
    if (_harnessAutoOpenId == id) {
      _harnessAutoOpenId = null;
      await preferences.remove(_harnessAutoOpenKey);
    }
    notifyListeners();
    return true;
  }
}
