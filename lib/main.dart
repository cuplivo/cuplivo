import 'features/update/pages/update_details.dart';
import 'features/update/widgets/update_restart_overlay.dart';
import 'core/services/media/media_file_store.dart';
import 'core/services/media/media_generation_runner.dart';
import 'features/media/providers/media_creation_controller.dart';
import 'features/side_panel/desktop_side_panel_controller.dart';
import 'core/services/scheduled_tasks_service.dart';
import 'core/services/usage/usage_recorder.dart';
import 'core/services/auth/provider_oauth_service.dart';
import 'package:Cuplivo/core/services/proactive_care_alarm_service.dart';
import 'package:Cuplivo/core/services/sandbox/workspace_channel.dart';
import 'package:Cuplivo/core/providers/external_mounts_provider.dart';
import 'package:Cuplivo/core/services/sandbox/environment_dependencies.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'dart:async';

import 'features/safe_launch/safe_launch.dart';
import 'features/safe_launch/safe_launch_page.dart';
import 'dart:ui' show AppExitResponse;
import 'l10n/app_localizations.dart';
import 'features/chat/utils/placeholder_titles.dart';
import 'features/group_chat/services/group_transcript.dart';
import 'features/harness/harness_navigation.dart';
import 'features/home/pages/home_page.dart';
import 'features/plugins/providers/plugin_provider.dart';
import 'features/plugins/services/plugin_submit_service.dart';
import 'features/migration/hive_to_sqlite_migration_page.dart';
import 'features/migration/hive_to_sqlite_migration_service.dart';
import 'desktop/desktop_home_page.dart';
import 'package:flutter/services.dart';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:window_manager/window_manager.dart';
import 'desktop/desktop_window_controller.dart';
import 'desktop/desktop_startup_service.dart';
import 'core/services/linux_window_service.dart';
import 'desktop/desktop_tray_controller.dart';
import 'desktop/windows_paste_fix.dart';
import 'shared/text_input/android_ime_selection.dart';
import 'shared/text_input/desktop_ime_connection.dart';
// import 'package:logging/logging.dart' as logging;
// Theme is now managed in SettingsProvider
import 'theme/theme_factory.dart';
import 'theme/palettes.dart';
import 'theme/custom_theme.dart';
import 'package:provider/provider.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'core/providers/user_provider.dart';
import 'core/providers/settings_provider.dart';
import 'core/providers/mcp_provider.dart';
import 'core/providers/tts_provider.dart';
import 'core/providers/asr_provider.dart';
import 'core/providers/assistant_provider.dart';
import 'core/providers/message_favorites_provider.dart';
import 'core/providers/harness_connection_provider.dart';
import 'core/services/harness/harness_tailcat_dialer.dart';
import 'core/services/harness/harness_tailcat_identity.dart';
import 'core/services/harness/harness_tailcat_probe.dart';
import 'core/services/harness/harness_tailcat_tunnels.dart';
import 'core/services/harness/harness_web_view_keep_alives.dart';
import 'features/search/controllers/conversation_search_controller.dart';
import 'core/providers/tag_provider.dart';
import 'core/providers/update_provider.dart';
import 'core/providers/quick_phrase_provider.dart';
import 'core/providers/instruction_injection_provider.dart';
import 'core/providers/instruction_injection_group_provider.dart';
import 'core/providers/world_book_provider.dart';
import 'core/providers/memory_provider.dart';
import 'core/providers/memory_provider_v2.dart';
import 'core/providers/backup_provider.dart';
import 'core/providers/local_snapshot_provider.dart';
import 'features/backup/local_snapshot_scheduler.dart';
import 'features/backup/external_backup_auto_scheduler.dart';
import 'core/providers/external_backup_auto_provider.dart';
import 'core/services/backup/backup_secure_password_store.dart';
import 'core/services/backup/backup_partials.dart';
import 'core/services/memory/memory_pipeline.dart';
import 'core/services/memory/memory_repository.dart';
import 'core/providers/s3_backup_provider.dart';
import 'core/providers/backup_reminder_provider.dart';
import 'core/providers/hotkey_provider.dart';
import 'core/providers/workspace_provider.dart';
import 'core/providers/group_chat_provider.dart';
import 'core/providers/chat_owners_provider.dart';
import 'core/services/workspace/workspace_binding_actions.dart';
import 'core/providers/environment_provider.dart';
import 'features/workspace/pages/environment_page.dart';
import 'features/workspace/pages/workspaces_page.dart';
import 'features/workspace/terminal/open_terminal.dart';
import 'features/workspace/widgets/files/conversation_files_panel.dart';
import 'features/workspace/workspace_navigation.dart';
import 'core/services/sandbox/environment_manager.dart';
import 'core/services/sandbox/mirror_service.dart';
import 'core/services/skills/skills_service.dart';
import 'core/services/workspace/tool_run_registry.dart';
import 'core/services/workspace/workspace_runtime.dart';
import 'core/services/workspace/workspace_runtime_bootstrap.dart';
import 'features/workspace/terminal/terminal_session_manager.dart';
import 'core/database/extension_entity_store.dart';
import 'core/database/database_installation_gate.dart';
import 'core/database/schema_migrations.dart';
import 'core/database/empty_database_recovery_guard.dart';
import 'core/database/private_data_storage.dart';
import 'core/database/app_database.dart';
import 'core/database/business_migration_engine.dart';
import 'core/database/business_preferences.dart';
import 'core/database/business_data.dart';
import 'core/database/business_repository.dart';
import 'core/database/business_startup_gate.dart';
import 'core/database/chat_database_gateway.dart';
import 'core/services/backup/backup_activity.dart';
import 'core/services/backup/local_snapshot_schedule.dart';
import 'core/services/chat/chat_service.dart';
import 'core/providers/sync_provider.dart';
import 'features/home/services/context_usage_service.dart';
import 'core/services/model_catalog/model_catalog_service.dart';
import 'core/services/model_spec/model_spec_resolver.dart';
import 'core/services/recycle/recycle_service.dart';
import 'core/services/business_state_reloader.dart';
import 'core/services/app_exit_flush.dart';
import 'core/services/backup/restore_archive_pruner.dart';
import 'core/services/backup/restore_business_lease.dart';
import 'core/services/backup/restore_startup_gate.dart';
import 'core/services/backup/restore_receipt.dart';
import 'core/services/mcp/mcp_tool_service.dart';
import 'core/services/logging/flutter_logger.dart';
import 'features/home/services/ask_user_interaction_service.dart';
import 'features/home/services/tool_approval_service.dart';
import 'utils/app_directories.dart';
import 'utils/platform_utils.dart';
import 'utils/sandbox_path_resolver.dart';
import 'shared/widgets/app_overlays.dart';
import 'shared/widgets/floating_ipad_padding.dart';
import 'shared/widgets/snackbar.dart';
import 'features/sync/widgets/sync_arrival_announcer.dart';
import 'shared/widgets/restore_failure_screen.dart';
import 'shared/widgets/restore_progress_screen.dart';
import 'shared/widgets/startup_progress_screen.dart';
import 'shared/widgets/windows_data_directory_startup.dart';
import 'core/services/storage/windows_data_directory.dart';
import 'shared/widgets/restore_outcome_notice.dart';
import 'shared/widgets/update_required_screen.dart';
import 'package:system_fonts/system_fonts.dart';
import 'dart:io'
    show
        Directory,
        File,
        FileSystemException,
        Platform,
        stderr; // kept for global override usage inside provider
import 'core/services/mobile_background.dart';
import 'core/services/notification_service.dart';
import 'features/home/controllers/chat_actions.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'core/models/workspace_binding.dart';
import 'core/services/browser/browser_workspace_resources.dart';
import 'core/services/workspace/workspace_file_access.dart';
import 'core/services/workspace/workspace_paths.dart';
import 'core/services/conversation_tool_permissions.dart';
import 'core/services/plugins/plugin_llm.dart';
import 'core/services/plugins/plugin_model_bindings.dart';
import 'features/plugins/widgets/plugin_web_host.dart';

final RouteObserver<ModalRoute<dynamic>> routeObserver =
    RouteObserver<ModalRoute<dynamic>>();
bool _didCheckUpdates = false; // one-time update check flag
bool _didEnsureAssistants = false; // ensure defaults after l10n ready
bool _didOpenHarnessAtLaunch = false;
bool _didWireWorkspace = false;
bool _didWireSyncReloaders = false;

/// Opens the assistant chosen as this device's launch page, if any.
///
/// Runs after the assistant list has loaded, so a restored or synced choice is
/// validated against the list that actually exists before it becomes a route.
/// A choice that no longer names a configured Harness is skipped: the launch
/// then falls through to the ordinary chat screen.
Future<void> _openHarnessAtLaunch(BuildContext ctx) async {
  try {
    final assistants = ctx.read<AssistantProvider>();
    await assistants.loaded;
    if (!ctx.mounted) return;
    final target = assistants.harnessAutoOpenAssistant;
    if (target == null) return;
    final navigator = rootNavigatorKey.currentState;
    if (navigator == null) return;
    await navigator.push<void>(harnessRouteForAssistant(target));
  } catch (_) {
    // Opening at launch is a convenience. A navigator that is not ready, or a
    // row deleted between the read and the push, must not fail the app.
  }
}

/// Tells sync how to refresh the providers that read business state, so a
/// session that applied entity or preference rows shows up without a restart
/// (ADR-0003 decision 8: apply → one state reload).
///
/// Settings comes first because providers that derive their own state from
/// settings (ASR, for one) refresh through its notification. Providers whose
/// state is read on demand rather than cached are absent on purpose.
void _wireSyncReloaders(BuildContext ctx) {
  try {
    final reloader = ctx.read<BusinessStateReloader>();
    reloader.register(
      () => ctx.read<SettingsProvider>().reloadAfterExternalChange(),
    );
    reloader.register(
      () => ctx.read<AssistantProvider>().reloadAfterExternalChange(),
    );
    reloader.register(
      () => ctx.read<McpProvider>().reloadAfterExternalChange(),
    );
    reloader.register(
      () => ctx.read<TagProvider>().reloadAfterExternalChange(),
    );
    reloader.register(
      () => ctx.read<UserProvider>().reloadAfterExternalChange(),
    );
    reloader.register(
      () => ctx.read<QuickPhraseProvider>().reloadAfterExternalChange(),
    );
    reloader.register(
      () => ctx.read<WorldBookProvider>().reloadAfterExternalChange(),
    );
    reloader.register(
      () =>
          ctx.read<InstructionInjectionProvider>().reloadAfterExternalChange(),
    );
    reloader.register(
      () => ctx
          .read<InstructionInjectionGroupProvider>()
          .reloadAfterExternalChange(),
    );
    reloader.register(
      () => ctx.read<TtsProvider>().reloadAfterExternalChange(),
    );
    // Memory entries ride sync as entity rows; this re-reads the current scope
    // without narrowing what the memory UI is showing.
    reloader.register(() => ctx.read<MemoryProviderV2>().reloadCurrentScope());
    // Skill records and bodies ride sync (slice 3): a record row arrives as an
    // entity row and a swapped-in directory changes what the service exposes,
    // so the rescan must run even when only a body moved.
    reloader.register(() => ctx.read<SkillsService>().rescan());
    // Workspace records ride sync (managed ones only; a linked folder stays on
    // the device that holds it). The list is cached and parsed, so without this
    // the peer's workspaces would sit in SQLite unseen until the next launch.
    reloader.register(
      () => ctx.read<WorkspaceProvider>().reloadAfterExternalChange(),
    );
    // Group chats are entity rows too, and their list is cached and parsed the
    // same way: a peer's new group would otherwise be invisible until relaunch.
    reloader.register(
      () => ctx.read<GroupChatProvider>().reloadAfterExternalChange(),
    );
  } catch (error) {
    debugPrint('Failed to wire sync reloaders: $error');
  }
}

void _wireWorkspaceServices(BuildContext ctx) {
  try {
    final chat = ctx.read<ChatService>();
    final workspaces = ctx.read<WorkspaceProvider>();
    final assistants = ctx.read<AssistantProvider>();
    Future<Directory>? storageSkills;
    BrowserWorkspaceResources.instance.bindingForSession = (sessionId) {
      final conversation = chat.getConversation(sessionId);
      return conversation == null
          ? null
          : '${WorkspaceBinding.fromExtras(conversation.extras).workspaceId}\n${conversation.assistantId}';
    };
    BrowserWorkspaceResources
        .instance
        .authorizeData = (sessionId, relativePath, write) async {
      if (!ctx.mounted) throw StateError('browser_workspace_not_bound');
      final mounts = ctx.read<ExternalMountsProvider>();
      final conversation = chat.getConversation(sessionId);
      final state = ConversationToolPermissions.forChat(chat).read(sessionId);
      final workspace = state?.workspaceId == null
          ? null
          : workspaces.byId(state!.workspaceId!);
      if (conversation == null || workspace == null) {
        throw StateError('browser_workspace_not_bound');
      }
      final tool = write ? 'write_file' : 'read_file';
      final root = await workspaces.hostRootFor(workspace);
      final skills = await (storageSkills ??=
          AppDirectories.getSkillsDirectory());
      await mounts.loaded;
      // Uses the existing path-zone rules without starting a shell/VM or
      // repeatedly resolving directory bookmarks for each auto-save.
      final paths = WorkspacePaths.sandboxed(
        workspaceHostRoot: root,
        sessionHostDir: (await AppDirectories.sessionDir(
          conversation.fileSessionId,
        )).path,
        skillsHostDir: skills.path,
        externalMounts: mounts.activeMounts,
      );
      await WorkspaceFileAccess(
        paths: paths,
        arguments: const {},
        permission: ToolCallPermission(
          toolName: tool,
          toolCallId: '',
          conversationId: sessionId,
          workspaceId: workspace.id,
          assistantId: state!.assistantId,
          readState: () =>
              ConversationToolPermissions.forChat(chat).read(sessionId),
          isEnabled: () =>
              workspaces.byId(workspace.id)?.isToolEnabled(tool) == true,
        ),
      ).resolve(relativePath, paths.modelRoot, write: write);
    };
    BrowserWorkspaceResources.instance.rootForSession = (sessionId) async {
      await workspaces.loaded;
      final conversation = chat.getConversation(sessionId);
      if (conversation == null) return null;
      final binding = WorkspaceBinding.fromExtras(conversation.extras);
      final workspace = binding.workspaceId == null
          ? null
          : workspaces.byId(binding.workspaceId!);
      if (workspace == null) return null;
      return Directory(await workspaces.hostRootFor(workspace));
    };
    BrowserWorkspaceResources.instance.sessionRootForSession =
        (sessionId) async {
          final conversation = chat.getConversation(sessionId);
          if (conversation == null) return null;
          return AppDirectories.sessionDir(conversation.fileSessionId);
        };
    chat.newConversationExtras = (assistantId) {
      if (assistantId == null) {
        return const <String, dynamic>{};
      }
      return workspaceExtrasForNewConversation(
        assistant: assistants.getById(assistantId),
        workspaceById: workspaces.byId,
      );
    };
    // Proactive care ("Ta的来信"): extras writes re-arm the Android alarm
    // through ChatService's central hook; it needs the owning assistant.
    chat.proactiveCareAssistantResolver = assistants.getById;
    chat.proactiveCareAssistantStoreLoaded = () => assistants.isLoaded;
    // Platforms that only announce a due letter (iOS) have no letter text yet,
    // so the arrival notification carries this localized line.
    ProactiveCareAlarmService.proactiveCareArrivalBodyResolver = () =>
        AppLocalizations.of(ctx)?.proactiveCareLetterArrivalBody;
    assistants.onAssistantUpdated = (assistant) {
      for (final conversation in chat.getAllConversations()) {
        if (conversation.assistantId != assistant.id) continue;
        unawaited(
          ProactiveCareAlarmService.sync(
            conversation: conversation,
            assistant: assistant,
          ),
        );
      }
    };
    WorkspaceNavigation.onOpenEnvironmentPage = openEnvironmentPage;
    WorkspaceNavigation.onOpenTerminal = (navContext, {command}) {
      openTerminal(
        navContext,
        conversationId: chat.currentConversationId,
        command: command,
      );
    };
    WorkspaceNavigation.onOpenWorkspaceFiles = (navContext, {path}) {
      final id = chat.currentConversationId;
      if (id != null) {
        showConversationFilesPanel(navContext, conversationId: id);
      } else {
        Navigator.of(
          navContext,
        ).push(MaterialPageRoute<void>(builder: (_) => const WorkspacesPage()));
      }
    };
  } catch (_) {}
}

Future<void> main(List<String> arguments) async {
  await runZoned(
    () async {
      SafeLaunchStartup? safeStartup;
      void showSafeMenu(SafeLaunchStartup startup) =>
          runApp(SafeLaunchApp(startup: startup));

      try {
        WidgetsFlutterBinding.ensureInitialized();
        if (PlatformUtils.isMobile) {
          await SafeLaunchShortcut.install();
          if (SafeLaunchShortcut.takePending()) {
            final startup = safeStartup = SafeLaunchStartup();
            showSafeMenu(startup);
            await startup.requested;
          }
        }
        // Balance polling follows the badge's visibility after each frame.
        VisibilityDetectorController.instance.updateInterval = Duration.zero;
        await DesktopStartupService.prepareLaunch(arguments);
        WindowsPasteFix.instance.install();
        AndroidImeSelection.instance.install();
        // A completion can launch the app after the user changes their settings.
        // Register for taps without prompting for permissions.
        if (Platform.isAndroid || Platform.isIOS) {
          try {
            await NotificationService.ensureInitialized();
          } catch (_) {}
        } else if (DesktopStartupService.isDesktop) {
          unawaited(NotificationService.ensureInitialized().catchError((_) {}));
        }
        FlutterLogger.installGlobalHandlers();
        // A letter alarm that wakes a killed process boots this whole
        // entrypoint under the foreground service. Answer the native handshake
        // here, before the database/restore startup, so the fire is handed over
        // as soon as the isolate runs and waits in the service (not in the
        // native deadline) for the home page to attach its delivery handler.
        unawaited(ProactiveCareAlarmService.installFireHandler());

        // The Linux runner starts hidden so decorations can be restored first.
        // Show before the restore gate so progress and failure screens stay visible.
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
          await _initDesktopWindow();
        }
        if (defaultTargetPlatform == TargetPlatform.windows) {
          await initializeWindowsDataDirectory(showWindow: _showStartupWindow);
        }
        final appDataDirectory = await AppDirectories.getAppDataDirectory();
        final upgradeProgress = _DatabaseUpgradePresentation();
        final onUpgrade = safeStartup == null ? upgradeProgress.show : null;
        final retained = await AppDirectories.documentsDirectoryFor(
          appDataDirectory,
        );
        if (retained != null) {
          try {
            await PrivateDataStorage.prepare(
              source: retained,
              target: appDataDirectory,
              onUpgradeStage: onUpgrade,
              onCopying: safeStartup != null
                  ? null
                  : () => runApp(
                      _StartupProgressApp.restore(
                        progress: ValueNotifier<RestoreStartupProgress>((
                          stage: RestoreStartupStage.protectingData,
                          detail: null,
                        )),
                      ),
                    ),
            );
            upgradeProgress.finish();
          } catch (error, stackTrace) {
            runApp(
              _RestoreFailureApp(
                report: StartupFailureReport.capture(
                  stage: StartupFailureStage.databaseAdmission,
                  error: error,
                  step: 'private_storage_activation',
                  stackTrace: stackTrace,
                ),
                appDataDirectory: appDataDirectory,
                privateStorageSource: retained,
              ),
            );
            return;
          }
        }
        late final RestoreReceipt? restoreOutcome;
        final restoreDiagnostics = RestoreStartupDiagnostics();
        RestoreBusinessLease? businessLease;
        // A restore large enough to take seconds would otherwise spend all of
        // them before the first frame, which is indistinguishable from a hang.
        // Only paint when there is actually work waiting: an ordinary launch
        // must not pay for a frame it immediately replaces.
        final restoreProgress =
            await RestoreStartupGate.hasPendingWork(
              appDataDirectory: appDataDirectory,
            )
            ? ValueNotifier<RestoreStartupProgress>((
                stage: RestoreStartupStage.checkingBackup,
                detail: null,
              ))
            : null;
        if (restoreProgress != null && safeStartup == null) {
          await _showStartupWindow();
          runApp(_StartupProgressApp.restore(progress: restoreProgress));
        }
        while (true) {
          try {
            // The lease remains process-owned through its internal registry until
            // process exit, preventing another instance from racing business I/O.
            businessLease ??= await RestoreBusinessLease.acquire(
              appDataDirectory: appDataDirectory,
            );
            restoreOutcome =
                await RestoreStartupGate.recoverAndRequireBusinessReady(
                  appDataDirectory: appDataDirectory,
                  businessLease: businessLease,
                  diagnostics: restoreDiagnostics,
                  onUpgradeStage: restoreProgress == null ? onUpgrade : null,
                  onStage: restoreProgress == null
                      ? null
                      : (stage) => restoreProgress.value = (
                          stage: stage,
                          detail: null,
                        ),
                  onProgress: restoreProgress == null
                      ? null
                      : (detail) => restoreProgress.value = (
                          stage: restoreProgress.value.stage,
                          detail: detail,
                        ),
                );
            break;
          } catch (error, stackTrace) {
            stderr.writeln('[RestoreStartupGate] $error\n$stackTrace');
            await _showStartupWindow();
            final report = StartupFailureReport.capture(
              stage: StartupFailureStage.restoreGate,
              error: error,
              step: 'recover_and_require_business_ready',
              stackTrace: stackTrace,
              restoreDetails: restoreDiagnostics.details,
            );
            final retry = report.blockedRestoreDirectory == null
                ? null
                : Completer<void>();
            runApp(
              _RestoreFailureApp(
                key: ObjectKey(report),
                report: report,
                appDataDirectory: appDataDirectory,
                businessLease: businessLease,
                retryRestore: retry == null
                    ? null
                    : () async {
                        if (!retry.isCompleted) retry.complete();
                      },
              ),
            );
            if (retry == null) return;
            await retry.future;
            if (safeStartup != null) {
              showSafeMenu(safeStartup);
            } else if (restoreProgress != null) {
              restoreProgress.value = (
                stage: RestoreStartupStage.checkingBackup,
                detail: null,
              );
              runApp(_StartupProgressApp.restore(progress: restoreProgress));
            }
          }
        }
        try {
          final prefs = await SharedPreferences.getInstance();
          final enabled = prefs.getBool('flutter_log_enabled_v1') ?? false;
          await FlutterLogger.setEnabled(enabled);
        } catch (_) {}
        // Trim Flutter global image cache to reduce memory pressure from large images
        try {
          PaintingBinding.instance.imageCache.maximumSize = 200;
          PaintingBinding.instance.imageCache.maximumSizeBytes =
              48 << 20; // ~48MB
        } catch (_) {}
        // Desktop (Windows) window setup: hide native title bar for custom Flutter bar
        if (defaultTargetPlatform != TargetPlatform.linux) {
          await _initDesktopWindow();
        }
        // Avoid preloading all system fonts at launch (huge memory on desktop)
        // Debug logging and global error handlers were enabled previously for diagnosis.
        // They are commented out now per request to reduce log noise.
        // FlutterError.onError = (FlutterErrorDetails details) { ... };
        // WidgetsBinding.instance.platformDispatcher.onError = (Object error, StackTrace stack) { ... };
        // logging.Logger.root.level = logging.Level.ALL;
        // logging.Logger.root.onRecord.listen((rec) { ... });
        // Cache current Documents directory to fix sandboxed absolute paths on iOS
        await SandboxPathResolver.init();
        // The recycle bin is the app's to attach, not the gateway's (ADR-0016):
        // the gateway is what test harnesses acquire too, and a bin that writes
        // files after a delete returns has no business in every harness. The
        // workspace root rides along because restoring a staged file needs the
        // same folder a sync landing writes into, and this is the one place that
        // knows where that is.
        ChatDatabaseGateway.instance.recycleFactory = (database) =>
            RecycleService(
              database,
              workspaceRoot: AppDirectories.workspaceFilesDir,
              // A skill's body moves into the bin beside its record, and a
              // restore puts it back under the root the skills service installs
              // into.
              skillsRoot: AppDirectories.getSkillsDirectory,
            );
        ChatDatabaseLease? processDatabaseLease;
        BusinessPreferences? businessPreferences;
        var recoveryAttempted = false;
        // Every call below can fail through drift's worker isolate, which erases
        // the distinction between them. Naming the current one is what lets the
        // failure screen say where startup actually stopped.
        var admissionStep = 'legacy_migration_check';
        while (true) {
          try {
            admissionStep = 'legacy_migration_check';
            final migrationDecision = await HiveToSqliteMigrationService.check(
              recoverInterruptedUpgrade: (directory) =>
                  DatabaseInstallationGate.recoverPreMigrationBackups(
                    directory,
                    onUpgradeStage: onUpgrade,
                  ),
            );
            if (migrationDecision.needsMigration) {
              await _showStartupWindow();
              runApp(
                MigrationApp(
                  service: HiveToSqliteMigrationService(
                    migrationDecision,
                    businessLease: businessLease,
                  ),
                  restoreOutcome: restoreOutcome?.state,
                ),
              );
              return;
            }
            admissionStep = 'installation_gate';
            final installationReceipt =
                await DatabaseInstallationGate.ensureReady(
                  appDataDirectory: appDataDirectory,
                  onUpgradeStage: onUpgrade,
                  allowDatabaseIdentityChange:
                      restoreOutcome?.selectedComponents.contains(
                        RestoreComponent.database,
                      ) ??
                      false,
                );
            upgradeProgress.finish();
            admissionStep = 'empty_database_recovery_check';
            if (restoreOutcome?.state == RestoreReceiptState.committed &&
                restoreOutcome!.selectedComponents.contains(
                  RestoreComponent.database,
                )) {
              await EmptyDatabaseRecoveryGuard.acknowledge(appDataDirectory);
            } else {
              await EmptyDatabaseRecoveryGuard.check(
                appDataDirectory: appDataDirectory,
                databaseId: installationReceipt.databaseId,
              );
            }
            final databaseFile = File(
              '${appDataDirectory.path}/${AppDatabase.databaseFileName}',
            );
            admissionStep = 'gateway_open';
            final databaseLease = await ChatDatabaseGateway.instance.acquire(
              databaseFile,
            );
            try {
              admissionStep = 'business_migration';
              final legacyPreferences =
                  await SharedPreferencesLegacyBusinessPreferences.open();
              final loadedBusinessPreferences =
                  await BusinessStartupGate.migrateAndLoad(
                    repository: databaseLease.businessRepository,
                    legacyPreferences: legacyPreferences,
                    loadPreferences: safeStartup == null,
                  );
              if (Platform.isWindows) {
                await BackupPartials.installationId(loadedBusinessPreferences);
              }
              processDatabaseLease = databaseLease;
              businessPreferences = loadedBusinessPreferences;
            } catch (_) {
              await databaseLease.release();
              rethrow;
            }
            break;
          } catch (error, stackTrace) {
            stderr.writeln('[DatabaseAdmission] $error\n$stackTrace');
            if (!recoveryAttempted) {
              recoveryAttempted = true;
              final recovery = await _recoverFailedAdmission(
                appDataDirectory,
                error,
              );
              if (recovery == _AdmissionRecovery.remigrate) {
                await _showStartupWindow();
                runApp(
                  MigrationApp(
                    service: HiveToSqliteMigrationService(
                      _legacyMigrationDecision(appDataDirectory),
                      businessLease: businessLease,
                    ),
                    restoreOutcome: restoreOutcome?.state,
                  ),
                );
                return;
              }
            }
            await _showStartupWindow();
            runApp(
              _RestoreFailureApp(
                report: StartupFailureReport.capture(
                  stage: StartupFailureStage.databaseAdmission,
                  error: error,
                  step: admissionStep,
                  stackTrace: stackTrace,
                ),
                appDataDirectory: appDataDirectory,
                businessLease: businessLease,
              ),
            );
            return;
          }
        }
        if (defaultTargetPlatform == TargetPlatform.windows) {
          try {
            await (await WindowsDataDirectory.instance).confirmStartup();
          } catch (error) {
            // Keep the retained source when confirmation cannot be persisted.
            stderr.writeln('[DataDirectoryConfirmation] $error');
          }
        }
        // Desktop exit hook: stop producers, drain writes, then close SQLite.
        if (PlatformUtils.isMobile &&
            SafeLaunchShortcut.takePending() &&
            safeStartup == null) {
          safeStartup = SafeLaunchStartup();
          showSafeMenu(safeStartup);
        }
        final chatService = ChatService(
          existingRepository: processDatabaseLease.chatRepository,
          safeLaunch: safeStartup != null,
        );
        final lease = processDatabaseLease;
        final preferences = businessPreferences;
        Future<void> openApp(SafeChatStart? safeChat) async {
          if (safeChat != null) SafeLaunchShortcut.takePending();
          UsageRecorder.instance
            ..isTemporaryConversation = chatService.isTemporaryConversation
            ..attach(lease.chatRepository.usageLedger);
          final mediaRunner = MediaGenerationRunner(
            repository: lease.mediaRepository,
            files: const MediaFileStore(),
            assistantForConversation: (id) =>
                chatService.getConversation(id)?.assistantId,
          );
          try {
            await mediaRunner.initialized;
            try {
              await mediaRunner.recoverBatchDeletions();
            } on FileSystemException catch (error) {
              stderr.writeln('[CreationCleanup] ${error.message}');
            }
            _installExitFlush(preferences, chatService, mediaRunner);
            ScheduledTasksService.configureDevice(preferences);
            // Best-effort trim of archived restore runs after a few cold starts.
            unawaited(_pruneRestoreArchive(appDataDirectory));
            unawaited(ModelCatalogService.instance.maybeAutoRefresh());
            // Enable edge-to-edge to allow content under system bars (Android)
            SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
            // Start app (Flutter log capture is toggleable and off by default)
            runApp(
              MyApp(
                databaseLease: lease,
                safeChat: safeChat,
                mediaRunner: mediaRunner,
                chatService: chatService,
                businessPreferences: preferences,
                appDataDirectory: appDataDirectory,
                restoreOutcome: restoreOutcome?.state,
              ),
            );
          } catch (_) {
            mediaRunner.dispose();
            rethrow;
          }
        }

        if (safeStartup != null) {
          safeStartup.admit(
            SafeLaunchData(chatService, lease.businessRepository, preferences),
            openApp,
          );
        } else {
          await openApp(null);
        }
      } catch (error, stackTrace) {
        if (!DesktopStartupService.isDesktop && safeStartup == null) {
          Error.throwWithStackTrace(error, stackTrace);
        }
        stderr.writeln('[DesktopStartup] $error\n$stackTrace');
        await _showStartupWindow();
        runApp(
          _RestoreFailureApp(
            report: StartupFailureReport.capture(
              stage: StartupFailureStage.databaseAdmission,
              step: safeStartup == null
                  ? 'desktop_initialization'
                  : 'safe_launch',
              error: error,
              stackTrace: stackTrace,
            ),
          ),
        );
      }
    },
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        FlutterLogger.logPrint(line);
        parent.print(zone, line);
      },
    ),
  );
}

enum _AdmissionRecovery { none, remigrate }

/// Names must mirror HiveToSqliteMigrationService.check().
const _legacyHiveSourceNames = <String>[
  'conversations.hive',
  'messages.hive',
  'tool_events_v1.hive',
];

bool _legacyHiveSourcesExist(Directory appDataDirectory) =>
    _legacyHiveSourceNames.any(
      (name) => File('${appDataDirectory.path}/$name').existsSync(),
    );

Future<_AdmissionRecovery> _recoverFailedAdmission(
  Directory appDataDirectory,
  Object error,
) async {
  final action = await DatabaseInstallationGate.recoveryActionFor(
    appDataDirectory: appDataDirectory,
    error: error,
    legacyHiveDataPresent: _legacyHiveSourcesExist(appDataDirectory),
  );
  switch (action) {
    case DatabaseRecoveryAction.promptRemigration:
      return _AdmissionRecovery.remigrate;
    case DatabaseRecoveryAction.promptUpgrade:
    case DatabaseRecoveryAction.none:
      return _AdmissionRecovery.none;
  }
}

HiveToSqliteMigrationDecision _legacyMigrationDecision(
  Directory appDataDirectory,
) {
  return HiveToSqliteMigrationDecision(
    needsMigration: true,
    appDataDir: appDataDirectory,
    sqliteFile: File(
      '${appDataDirectory.path}/${AppDatabase.databaseFileName}',
    ),
    hiveFiles: [
      for (final name in _legacyHiveSourceNames)
        if (File('${appDataDirectory.path}/$name').existsSync())
          File('${appDataDirectory.path}/$name'),
    ],
  );
}

class _DatabaseUpgradePresentation {
  ValueNotifier<DatabaseUpgradeStage>? _progress;

  void show(DatabaseUpgradeStage stage) {
    final progress = _progress;
    if (progress != null) {
      progress.value = stage;
      return;
    }
    final notifier = ValueNotifier(stage);
    _progress = notifier;
    runApp(_StartupProgressApp.databaseUpgrade(progress: notifier));
    unawaited(_showStartupWindow(respectHiddenLaunch: true));
  }

  void finish() {
    _progress?.value = DatabaseUpgradeStage.opening;
    _progress = null;
  }
}

Future<void> _showStartupWindow({bool respectHiddenLaunch = false}) async {
  if (!DesktopStartupService.isDesktop) return;
  try {
    if (respectHiddenLaunch &&
        await DesktopStartupService.hideProgressWindow()) {
      return;
    }
    DesktopStartupService.cancelDeferredLaunch();
    await windowManager.ensureInitialized();
    if (respectHiddenLaunch && await windowManager.isVisible()) return;
    if (defaultTargetPlatform == TargetPlatform.windows) {
      await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
      await windowManager.show();
      await windowManager.focus();
      return;
    }
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(title: 'Cuplivo'),
      () async {
        await windowManager.show();
        await windowManager.focus();
      },
    );
  } catch (error) {
    stderr.writeln('[StartupWindow] $error');
  }
}

/// Uses defaults while the user's database and settings are unavailable.
class _StartupProgressApp extends StatelessWidget {
  _StartupProgressApp.restore({
    required ValueNotifier<RestoreStartupProgress> progress,
  }) : screen = RestoreProgressScreen(progress: progress);

  _StartupProgressApp.databaseUpgrade({
    required ValueNotifier<DatabaseUpgradeStage> progress,
  }) : screen = DatabaseUpgradeProgressScreen(progress: progress);

  final Widget screen;

  @override
  Widget build(BuildContext context) {
    final palette = ThemePalettes.defaultPalette;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Cuplivo',
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: buildLightThemeForScheme(palette.light),
      darkTheme: buildDarkThemeForScheme(palette.dark),
      home: screen,
    );
  }
}

class _RestoreFailureApp extends StatelessWidget {
  const _RestoreFailureApp({
    super.key,
    required this.report,
    this.appDataDirectory,
    this.businessLease,
    this.privateStorageSource,
    this.retryRestore,
  });

  final StartupFailureReport report;
  final Directory? appDataDirectory;
  final Directory? privateStorageSource;
  final RestoreBusinessLease? businessLease;
  final Future<void> Function()? retryRestore;

  @override
  Widget build(BuildContext context) {
    final palette = ThemePalettes.defaultPalette;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Cuplivo',
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: buildLightThemeForScheme(palette.light),
      darkTheme: buildDarkThemeForScheme(palette.dark),
      home: report.diagnosticCode == 'database_schema_too_new'
          ? UpdateRequiredScreen(diagnosticCode: report.diagnosticCode)
          : RestoreFailureScreen(
              report: report,
              restart: PlatformUtils.restartApp,
              retryRestore: retryRestore,
              appDataDirectory: appDataDirectory,
              privateStorageSource: privateStorageSource,
              businessLease: businessLease,
            ),
    );
  }
}

Future<void> _initDesktopWindow() async {
  if (kIsWeb) return;
  try {
    if (defaultTargetPlatform == TargetPlatform.windows) {
      await windowManager.ensureInitialized();
      await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    }
    final linuxHideTitleBar =
        LinuxWindowService.isSupported &&
        ((await SharedPreferences.getInstance()).getBool(
              LinuxWindowService.hideTitleBarKey,
            ) ??
            false);
    // Initialize and show desktop window with persisted size/position
    await DesktopWindowController.instance.initializeAndShow(
      title: 'Cuplivo',
      linuxHideTitleBar: linuxHideTitleBar,
      show: !DesktopStartupService.deferWindow,
    );
  } catch (_) {
    // Native runners can start hidden; a failed geometry restore must still
    // leave a visible window on every desktop platform.
    await _showStartupWindow();
  }
}

// Removed eager system font preloading to reduce memory footprint at launch.

AppLifecycleListener? _exitFlushListener;

/// Desktop-only: mobile process kills cannot be intercepted, and SQLite WAL
/// already protects committed transactions. On desktop, close the worker
/// before engine shutdown so native finalizers do not race isolate teardown.
void _installExitFlush(
  BusinessPreferences businessPreferences,
  ChatService chatService,
  MediaGenerationRunner mediaRunner,
) {
  if (kIsWeb) return;
  final isDesktop =
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.linux;
  if (!isDesktop || _exitFlushListener != null) return;
  AppExitFlush.register(DesktopSidePanelController.instance.flush);
  AppExitFlush.register(businessPreferences.flushPendingWrites);
  AppExitFlush.register(ChatActions.flushActiveGenerationProgress);
  AppExitFlush.configureShutdown(
    prepare: () async {
      try {
        await Future.wait([
          ScheduledTasksService.instance.stopForExit(),
          ChatActions.prepareForExit(),
          mediaRunner.shutdown(),
        ]);
      } finally {
        await UsageRecorder.instance.detach();
        await chatService.close();
      }
    },
    close: () async {
      try {
        await businessPreferences.close();
      } finally {
        await ChatDatabaseGateway.instance.shutdown();
      }
    },
  );
  _exitFlushListener = AppLifecycleListener(
    onExitRequested: () async {
      // A close that hides to the tray is not a quit. Windows delivers the
      // window's close as this request *before* the window-manager delegate sees
      // WM_CLOSE, so the tray controller has to answer it here: hide, and tell
      // the engine not to exit (`cancel` is what stops it re-dispatching the
      // close). Nothing is flushed — the process keeps running, queues included,
      // and the tailcat sync listener stays up (#1036).
      try {
        if (await DesktopTrayController.instance.hideForExitRequest()) {
          return AppExitResponse.cancel;
        }
      } catch (_) {}
      // Not a hide: the controller has also cleared the close-to-tray gate, so
      // the close the engine re-dispatches after our `exit` below really lands.
      // Resources that live with the process are handed back first — the
      // tailcat listener and its tunnel — and the flush second, which stops
      // the producers, drains the write queues and closes the database once.
      // Both are idempotent and both are bounded: a stuck handler must not
      // leave the process unkillable after macOS answers NSTerminateLater.
      try {
        await AppShutdown.runAll().timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
      } catch (_) {}
      await AppExitFlush.shutdown();
      return AppExitResponse.exit;
    },
  );
}

Future<void> _pruneRestoreArchive(Directory appDataDirectory) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    const key = RestoreArchivePruner.coldStartsKey;
    await RestoreArchivePruner(
      appDataDirectory: appDataDirectory,
      readColdStarts: () async => prefs.getInt(key) ?? 0,
      writeColdStarts: (count) => prefs.setInt(key, count),
    ).pruneAfterSuccessfulColdStart();
  } catch (_) {}
}

class MigrationApp extends StatelessWidget {
  const MigrationApp({super.key, required this.service, this.restoreOutcome});

  final HiveToSqliteMigrationService service;
  final RestoreReceiptState? restoreOutcome;

  @override
  Widget build(BuildContext context) {
    final palette = ThemePalettes.defaultPalette;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Cuplivo',
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: buildLightThemeForScheme(palette.light),
      darkTheme: buildDarkThemeForScheme(palette.dark),
      builder: (context, child) =>
          AppSnackBarOverlay(child: child ?? const SizedBox.shrink()),
      home: RestoreOutcomeNotice(
        outcome: restoreOutcome,
        child: HiveToSqliteMigrationPage(service: service),
      ),
    );
  }
}

/// Holds [EnvironmentManager] / [MirrorService] until [createWorkspaceStack]
/// finishes after the first frame.
class _WorkspaceStackHolder extends ChangeNotifier {
  EnvironmentManager? environmentManager;
  MirrorService? mirrors;
  EnvironmentDependencies? dependencies;

  void apply(WorkspaceStack stack) {
    environmentManager = stack.environmentManager;
    mirrors = stack.mirrors;
    dependencies = stack.dependencies;
    notifyListeners();
  }
}

class MyApp extends StatelessWidget {
  const MyApp({
    super.key,
    required this.databaseLease,
    required this.chatService,
    required this.mediaRunner,
    required this.businessPreferences,
    required this.appDataDirectory,
    this.restoreOutcome,
    this.safeChat,
  });

  final SafeChatStart? safeChat;
  final ChatDatabaseLease databaseLease;
  final ChatService chatService;
  final MediaGenerationRunner mediaRunner;
  final BusinessPreferences businessPreferences;
  final Directory appDataDirectory;

  final RestoreReceiptState? restoreOutcome;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<BusinessRepository>.value(
          value: databaseLease.businessRepository,
        ),
        Provider<BusinessPreferences>.value(value: businessPreferences),
        if (databaseLease.recycleService case final recycle?)
          Provider<RecycleService>.value(value: recycle),
        Provider<BusinessStateReloader>(
          create: (_) => BusinessStateReloader(businessPreferences),
        ),
        ChangeNotifierProvider(
          create: (_) => UserProvider(preferences: businessPreferences),
        ),
        ChangeNotifierProvider(create: (_) => chatService),
        ChangeNotifierProvider(
          create: (ctx) => SyncProvider(
            chatService: ctx.read<ChatService>(),
            repository: databaseLease.chatRepository,
            businessRepository: databaseLease.businessRepository,
            businessPreferences: businessPreferences,
            reloader: ctx.read<BusinessStateReloader>(),
            syncDirectory: AppDirectories.getSyncDirectory,
            // The same bin the delete paths stage into: a workspace file a
            // sync round replaces or removes goes here too (ADR-0016).
            recycle: databaseLease.recycleService,
          ),
        ),
        ChangeNotifierProvider(create: (_) => McpToolService()),
        ChangeNotifierProvider(create: (_) => ToolApprovalService()),
        ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
        ChangeNotifierProvider(
          create: (ctx) => AssistantProvider(
            preferences: businessPreferences,
            chatService: ctx.read<ChatService>(),
          ),
        ),
        // One identity backs both the key row in settings and every tunnel:
        // the allow-list entry a user copies has to be the key that dials.
        Provider<HarnessTailcatIdentityStore>(
          create: (_) => FileHarnessTailcatIdentityStore(),
        ),
        Provider<HarnessTailcatTunnels>(
          create: (ctx) {
            final identity = ctx.read<HarnessTailcatIdentityStore>();
            return HarnessTailcatTunnels(
              dialer: (address) async => createHarnessTailcatDialer(
                address,
                privateKey: (await identity.load()).privateKey,
              ),
            );
          },
          dispose: (_, tunnels) => unawaited(tunnels.closeAll()),
        ),
        // One page per assistant survives closing the WebUI. The cache is
        // disposed with the provider graph, and the connection provider
        // releases pages the assistant list no longer names.
        Provider<HarnessWebViewKeepAlives>(
          create: (_) => HarnessWebViewKeepAlives(),
          dispose: (_, keepAlives) => keepAlives.dispose(),
        ),
        ChangeNotifierProvider(
          create: (ctx) {
            final tunnels = ctx.read<HarnessTailcatTunnels>();
            return HarnessConnectionProvider(
              assistants: ctx.read<AssistantProvider>(),
              tailcatProbe: HarnessTailcatProbe(tunnels: tunnels),
              tailcatTunnels: tunnels,
              keepAlives: ctx.read<HarnessWebViewKeepAlives>(),
            );
          },
        ),
        ChangeNotifierProvider(
          create: (ctx) => ConversationSearchController(
            chatService: ctx.read<ChatService>(),
            assistantProvider: ctx.read<AssistantProvider>(),
            businessPreferences: businessPreferences,
          ),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              MessageFavoritesProvider(databaseLease.chatRepository.favorites),
        ),
        ChangeNotifierProvider(
          create: (ctx) {
            final assistants = ctx.read<AssistantProvider>();
            DesktopSidePanelController.instance.bindPreferences(
              businessPreferences,
            );
            if (DesktopStartupService.isDesktop) {
              DesktopSidePanelController.instance.bindChat(chatService);
            }
            final settings = SettingsProvider(
              businessPreferences,
              mediaOutputsSaved: mediaRunner.mediaOutputsSaved,
              backupPasswordStore: BackupSecurePasswordStore(
                namespace: Platform.isWindows
                    ? businessPreferences.getString(
                        BackupPartials.installationKey,
                      )
                    : null,
              ),
              onProviderModelsRetired:
                  assistants.clearModelSelectionsForProvider,
            );
            unawaited(
              settings.loaded.then((_) => settings.incrementAppLaunchCount()),
            );
            unawaited(
              ProviderOAuthService.instance.syncOutdatedModels(settings),
            );
            return settings;
          },
        ),
        ChangeNotifierProvider.value(value: mediaRunner),
        // Below SettingsProvider on purpose: the model roles resolve through
        // the app's settings, so this provider's `create` reads it. Sitting
        // above used to be a latent ordering bug — nothing read the plugin
        // layer early enough to notice, and then a footer did, and the first
        // frame after startup painted an ErrorWidget.
        //
        // Plugin services are built on first use.
        // One bindings instance for the app: the file is the state, and two
        // readers racing to write it would be two answers to one question.
        Provider<PluginModelBindings>(
          create: (_) => PluginModelBindings(
            File('${appDataDirectory.path}/${PluginModelBindings.fileName}'),
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) {
            final bindings = ctx.read<PluginModelBindings>();
            // The usage ledger stores what a person reads, not the key it was
            // written under. Both sources are already above this provider.
            final settings = ctx.read<SettingsProvider>();
            final assistants = ctx.read<AssistantProvider>();
            final chatService = ctx.read<ChatService>();
            // A page's one write: a step back to the tool call that opened it.
            // The reply is started, not awaited — the page's submit already
            // succeeded once the step is stored, and a generation can take
            // longer than the page's bridge timeout.
            final submit = PluginSubmitService(
              chat: chatService,
              replyBlocker: (conversationId) {
                final actions = ChatActions.current;
                if (actions == null) return 'no_chat_surface';
                if (actions.isSendInFlight(conversationId) ||
                    actions.activeStreamingMessageId(conversationId) != null ||
                    chatService.contextCompression.blocksSending(
                      conversationId,
                    )) {
                  return 'conversation_busy';
                }
                return null;
              },
              triggerReply: (message, conversation) {
                final actions = ChatActions.current;
                if (actions == null) return;
                // `assistantAsNewReply` + `preserveFollowingMessages` is the
                // narrow shape A11c needs: a new assistant reply is anchored
                // after the tool result, and nothing below it is removed.
                unawaited(
                  actions
                      .regenerateAtMessage(
                        message: message,
                        conversation: conversation,
                        assistantAsNewReply: true,
                        preserveFollowingMessages: true,
                      )
                      .then<void>(
                        (_) {},
                        onError: (Object error) {
                          debugPrint('plugin submit: reply failed: $error');
                        },
                      ),
                );
              },
            );
            final pluginProvider = PluginProvider(
              directoryLoader: AppDirectories.getPluginsDirectory,
              // Read per call, not copied: the shell rebuilds when the user
              // switches language, and the next plugin render must see it.
              localeOf: () =>
                  (settings.appLocaleForMaterialApp ??
                          WidgetsBinding.instance.platformDispatcher.locale)
                      .toLanguageTag(),
              providerNameOf: (id) => settings.providerConfigs[id]?.name,
              modelNameOf: (providerId, modelId) {
                final config = settings.providerConfigs[providerId];
                if (config == null) return null;
                try {
                  return ModelSpecResolver.instance
                      .spec(config, modelId)
                      .displayName;
                } catch (_) {
                  return null;
                }
              },
              assistantNameOf: (id) {
                for (final assistant in assistants.assistants) {
                  if (assistant.id == id) return assistant.name;
                }
                return null;
              },
              // Model roles resolve through the same settings the rest of the
              // app reads; the bindings themselves are device-local.
              modelBindings: bindings,
              llm: PluginLlm(ctx.read<SettingsProvider>(), bindings),
              submit: (pluginId, context, invitation, result) => submit.submit(
                pluginId: pluginId,
                context: context,
                invitation: invitation,
                result: result,
              ),
              // The row is what tells a paired device the plugin exists; the
              // folder rides sync on its own schedule, as a skill body does.
              writeSyncRow: (id, row) async {
                final store = databaseLease.extensionEntityStore;
                final kind = BusinessEntityKind.plugin.extensionKind!;
                if (row == null) {
                  await store.delete(kind, id);
                } else {
                  await store.upsert(kind, id, row);
                }
              },
            );
            // A plugin's display name is a string baked into its summary, so a
            // language switch has to relabel the list; the folders are not read
            // again. The same function the pages use answers here, so the first
            // label is already the language the app is showing.
            String localeTag() =>
                (settings.appLocaleForMaterialApp ??
                        WidgetsBinding.instance.platformDispatcher.locale)
                    .toLanguageTag();
            pluginProvider.applyLocale(localeTag());
            settings.addListener(() => pluginProvider.applyLocale(localeTag()));
            return pluginProvider;
          },
        ),
        ChangeNotifierProvider(
          create: (context) => MediaCreationController(
            runner: mediaRunner,
            settings: context.read<SettingsProvider>(),
            preferences: businessPreferences,
          ),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              InstructionInjectionProvider(preferences: businessPreferences),
        ),
        ChangeNotifierProvider(
          create: (_) => WorldBookProvider(preferences: businessPreferences),
        ),
        ChangeNotifierProvider(
          create: (_) => MemoryProviderV2(
            repository: MemoryRepository(businessPreferences),
            chatRepository: databaseLease.chatRepository,
          ),
        ),
        ChangeNotifierProvider(
          create: (_) => TagProvider(preferences: businessPreferences),
        ),
        ChangeNotifierProvider(
          create: (_) => TtsProvider(preferences: businessPreferences),
        ),
        ChangeNotifierProvider(
          create: (ctx) =>
              AsrProvider(settingsProvider: ctx.read<SettingsProvider>()),
        ),
        ChangeNotifierProvider(create: (_) => UpdateProvider()),
        ChangeNotifierProvider(
          create: (_) => QuickPhraseProvider(preferences: businessPreferences),
        ),
        ChangeNotifierProvider(
          create: (_) => InstructionInjectionGroupProvider(
            preferences: businessPreferences,
          ),
        ),
        ChangeNotifierProvider(
          create: (_) => MemoryProvider(preferences: businessPreferences),
        ),
        Provider<ExtensionEntityStore>.value(
          value: databaseLease.extensionEntityStore,
        ),
        if (WorkspaceChannel.isSupportedPlatform)
          ChangeNotifierProvider(
            lazy: false,
            create: (ctx) =>
                ExternalMountsProvider(store: ctx.read<ExtensionEntityStore>()),
          ),
        ChangeNotifierProvider(
          create: (ctx) => WorkspaceProvider(
            store: ctx.read<ExtensionEntityStore>(),
            assistants: ctx.read<AssistantProvider>(),
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) => GroupChatProvider(
            store: ctx.read<ExtensionEntityStore>(),
            chatService: ctx.read<ChatService>(),
            businessRepository: ctx.read<BusinessRepository>(),
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) => ChatOwnersProvider(
            assistants: ctx.read<AssistantProvider>(),
            groups: ctx.read<GroupChatProvider>(),
            preferences: businessPreferences,
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) => SkillsService(
            store: ctx.read<ExtensionEntityStore>(),
            bundledAssets: rootBundle,
            // A deleted skill's body rides with its record into the bin, so the
            // deletion is undoable like every other one (ADR-0016).
            recycle: databaseLease.recycleService,
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) => EnvironmentProvider(
            preferences: businessPreferences,
            proxySettings: WorkspaceChannel.isSupportedPlatform
                ? ctx.read<SettingsProvider>()
                : null,
          ),
        ),
        ChangeNotifierProvider(create: (_) => _WorkspaceStackHolder()),
        ChangeNotifierProvider(
          create: (ctx) {
            final provider = WorkspaceRuntimeProvider();
            final extras = ctx.read<_WorkspaceStackHolder>();
            final env = ctx.read<EnvironmentProvider>();
            provider.initialization = (() async {
              try {
                final stack = await createWorkspaceStack(env: env);
                applyWorkspaceStack(provider, stack);
                extras.apply(stack);
              } catch (error, stackTrace) {
                debugPrint(
                  'Failed to create workspace stack: $error\n$stackTrace',
                );
              }
            })();
            unawaited(provider.initialization);
            return provider;
          },
        ),
        ChangeNotifierProvider(
          create: (ctx) => McpProvider(
            preferences: businessPreferences,
            workspaceRuntime: ctx.read<WorkspaceRuntimeProvider>(),
            environment: ctx.read<EnvironmentProvider>(),
            workspaces: ctx.read<WorkspaceProvider>(),
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) => ContextUsageService(
            chatService: ctx.read<ChatService>(),
            settings: ctx.read<SettingsProvider>(),
            assistants: ctx.read<AssistantProvider>(),
            instructions: ctx.read<InstructionInjectionProvider>(),
            worldBooks: ctx.read<WorldBookProvider>(),
            memories: ctx.read<MemoryProviderV2>(),
            toolChanges: ctx.read<McpProvider>(),
          ),
        ),
        ProxyProvider<_WorkspaceStackHolder, EnvironmentManager?>(
          update: (_, extras, __) => extras.environmentManager,
        ),
        ProxyProvider<_WorkspaceStackHolder, MirrorService?>(
          update: (_, extras, __) => extras.mirrors,
        ),
        ListenableProxyProvider<
          _WorkspaceStackHolder,
          EnvironmentDependencies?
        >(update: (_, extras, __) => extras.dependencies),
        ChangeNotifierProvider(create: (_) => ToolRunRegistry()),
        ChangeNotifierProvider(
          create: (ctx) {
            final environment = ctx.read<EnvironmentProvider>();
            return TerminalSessionManager(
              loadEnvironment: () async =>
                  (await environment.loadExecutionConfig()).variables,
            );
          },
        ),
        Provider<MemoryPipelineService>(
          create: (ctx) {
            final memoryV2 = ctx.read<MemoryProviderV2>();
            return MemoryPipelineService(
              chatService: ctx.read<ChatService>(),
              repository: memoryV2.repository,
              chatRepository: memoryV2.chatRepository,
              settings: () => ctx.read<SettingsProvider>(),
              assistants: () => ctx.read<AssistantProvider>(),
              memoryV2: () => ctx.read<MemoryProviderV2>(),
            );
          },
        ),
        ChangeNotifierProvider(
          create: (ctx) {
            final settings = ctx.read<SettingsProvider>();
            return BackupReminderProvider(
              preferences: businessPreferences,
              onDisabled: () async {
                if (settings.autoBackupEnabled) {
                  await settings.setAutomaticBackup(false);
                }
              },
            );
          },
        ),
        // Desktop hotkeys provider
        ChangeNotifierProvider(create: (_) => HotkeyProvider()),
        ChangeNotifierProvider(
          create: (ctx) => BackupProvider(
            chatService: ctx.read<ChatService>(),
            businessRepository: databaseLease.businessRepository,
            businessPreferences: businessPreferences,
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) => S3BackupProvider(
            chatService: ctx.read<ChatService>(),
            businessRepository: databaseLease.businessRepository,
            businessPreferences: businessPreferences,
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) => ExternalBackupAutoProvider(
            preferences: businessPreferences,
            settings: ctx.read<SettingsProvider>(),
            reminder: ctx.read<BackupReminderProvider>(),
            webdav: ctx.read<BackupProvider>(),
            s3: ctx.read<S3BackupProvider>(),
          ),
        ),
        ChangeNotifierProvider(
          create: (ctx) => LocalSnapshotProvider(
            appDataDirectory: appDataDirectory,
            chatService: ctx.read<ChatService>(),
            businessRepository: databaseLease.businessRepository,
            businessPreferences: businessPreferences,
            isBusy: () {
              // Never compete with a reply the user is watching, nor with a
              // backup, restore or import that is already holding the
              // database. Local-file restores also use the process-wide tracker.
              if (ChatActions.hasAnyActiveGeneration) {
                return LocalSnapshotSkipReason.generating;
              }
              if (BackupActivity.isActive ||
                  ctx.read<BackupProvider>().busy ||
                  ctx.read<S3BackupProvider>().busy) {
                return LocalSnapshotSkipReason.busy;
              }
              return null;
            },
          ),
        ),
      ],
      child: Builder(
        builder: (context) {
          final settings = context.watch<SettingsProvider>();
          // Apply global proxy overrides when settings change
          settings.applyGlobalProxyOverridesIfNeeded();
          // Lazily ensure system fonts only if user selected a system family (desktop only)
          // Load ONLY selected families to avoid huge memory from loading all system fonts.
          WidgetsBinding.instance.addPostFrameCallback((_) async {
            try {
              final isDesktop =
                  !kIsWeb &&
                  (defaultTargetPlatform == TargetPlatform.windows ||
                      defaultTargetPlatform == TargetPlatform.macOS ||
                      defaultTargetPlatform == TargetPlatform.linux);
              if (!isDesktop) return;
              // Selected system app/code fonts (not local alias)
              final wantsAppSystem =
                  (settings.appFontFamily?.isNotEmpty == true) &&
                  (settings.appFontLocalAlias == null ||
                      settings.appFontLocalAlias!.isEmpty);
              final wantsCodeSystem =
                  (settings.codeFontFamily?.isNotEmpty == true) &&
                  (settings.codeFontLocalAlias == null ||
                      settings.codeFontLocalAlias!.isEmpty);
              if (wantsAppSystem || wantsCodeSystem) {
                final sf = SystemFonts();
                if (wantsAppSystem) {
                  final fam = settings.appFontFamily!;
                  try {
                    await sf.loadFont(fam);
                  } catch (_) {}
                }
                if (wantsCodeSystem) {
                  final fam = settings.codeFontFamily!;
                  try {
                    if (fam != settings.appFontFamily) await sf.loadFont(fam);
                  } catch (_) {}
                }
              }
            } catch (_) {}
          });
          if (!_didCheckUpdates) {
            _didCheckUpdates = true;
            WidgetsBinding.instance.addPostFrameCallback((_) async {
              await settings.loaded;
              if (!context.mounted) return;
              final updates = context.read<UpdateProvider>();
              try {
                await updates.initialize();
                final ctx = rootNavigatorKey.currentState?.overlay?.context;
                if (ctx != null &&
                    ctx.mounted &&
                    updates.previousVersion != null) {
                  final l = AppLocalizations.of(ctx)!;
                  showAppSnackBar(
                    ctx,
                    message: l.appUpdateInstalled(updates.currentVersion),
                    type: NotificationType.success,
                    duration: const Duration(seconds: 6),
                    actionLabel: l.appUpdateWhatsNew,
                    onAction: () {
                      final current =
                          rootNavigatorKey.currentState?.overlay?.context;
                      if (current != null) {
                        showUpdateDetails(current, whatsNew: true);
                      }
                    },
                  );
                }
                if (settings.autoCheckAppUpdates) {
                  await updates.checkForUpdates(
                    country: WidgetsBinding
                        .instance
                        .platformDispatcher
                        .locale
                        .countryCode,
                  );
                }
              } catch (e) {
                debugPrint('Update initialization: $e');
              }
            });
          }
          return DynamicColorBuilder(
            builder: (lightDynamic, darkDynamic) {
              // if (lightDynamic != null) {
              //   debugPrint('[DynamicColor] Light dynamic detected. primary=${lightDynamic.primary.value.toRadixString(16)} surface=${lightDynamic.surface.value.toRadixString(16)}');
              // } else {
              //   debugPrint('[DynamicColor] Light dynamic not available');
              // }
              // if (darkDynamic != null) {
              //   debugPrint('[DynamicColor] Dark dynamic detected. primary=${darkDynamic.primary.value.toRadixString(16)} surface=${darkDynamic.surface.value.toRadixString(16)}');
              // } else {
              //   debugPrint('[DynamicColor] Dark dynamic not available');
              // }
              final isAndroid =
                  Theme.of(context).platform == TargetPlatform.android;
              // Update dynamic color capability for settings UI (avoid notify during build)
              final dynSupported =
                  isAndroid && (lightDynamic != null || darkDynamic != null);
              WidgetsBinding.instance.addPostFrameCallback((_) {
                try {
                  settings.setDynamicColorSupported(dynSupported);
                } catch (_) {}
              });

              // Initialize desktop hotkeys on supported platforms
              WidgetsBinding.instance.addPostFrameCallback((_) async {
                try {
                  final isDesktop =
                      !kIsWeb &&
                      (defaultTargetPlatform == TargetPlatform.windows ||
                          defaultTargetPlatform == TargetPlatform.macOS ||
                          defaultTargetPlatform == TargetPlatform.linux);
                  if (isDesktop) {
                    await context.read<HotkeyProvider>().initialize();
                  }
                } catch (_) {}
              });

              final useDyn = isAndroid && settings.useDynamicColor;
              final custom = settings.selectedCustomTheme;
              final palette =
                  settings.themePaletteId == ThemePalettes.customPaletteId &&
                      custom != null
                  ? buildCustomThemePalette(custom)
                  : ThemePalettes.byId(settings.themePaletteId);

              final light = buildLightThemeForScheme(
                palette.light,
                dynamicScheme: useDyn ? lightDynamic : null,
                pureBackground: settings.usePureBackground,
                layeredSurfaces: settings.useLayeredSurfaces,
              );
              final dark = buildDarkThemeForScheme(
                palette.dark,
                dynamicScheme: useDyn ? darkDynamic : null,
                pureBackground: settings.usePureBackground,
                layeredSurfaces: settings.useLayeredSurfaces,
              );
              // Resolve effective app font family (system/local alias)
              String? effectiveAppFontFamily() {
                final fam = settings.appFontFamily;
                if (fam == null || fam.isEmpty) return null;
                return fam;
              }

              final effectiveAppFont = effectiveAppFontFamily();

              // Apply user-selected app font to theme text styles and app bar
              ThemeData applyAppFont(ThemeData base) {
                if (effectiveAppFont == null || effectiveAppFont.isEmpty) {
                  return base;
                }
                TextStyle? withFamily(TextStyle? s) =>
                    s?.copyWith(fontFamily: effectiveAppFont);
                TextTheme apply(TextTheme t) => t.copyWith(
                  displayLarge: withFamily(t.displayLarge),
                  displayMedium: withFamily(t.displayMedium),
                  displaySmall: withFamily(t.displaySmall),
                  headlineLarge: withFamily(t.headlineLarge),
                  headlineMedium: withFamily(t.headlineMedium),
                  headlineSmall: withFamily(t.headlineSmall),
                  titleLarge: withFamily(t.titleLarge),
                  titleMedium: withFamily(t.titleMedium),
                  titleSmall: withFamily(t.titleSmall),
                  bodyLarge: withFamily(t.bodyLarge),
                  bodyMedium: withFamily(t.bodyMedium),
                  bodySmall: withFamily(t.bodySmall),
                  labelLarge: withFamily(t.labelLarge),
                  labelMedium: withFamily(t.labelMedium),
                  labelSmall: withFamily(t.labelSmall),
                );
                final bar = base.appBarTheme;
                final appBar = bar.copyWith(
                  titleTextStyle: (bar.titleTextStyle ?? const TextStyle())
                      .copyWith(fontFamily: effectiveAppFont),
                  toolbarTextStyle: (bar.toolbarTextStyle ?? const TextStyle())
                      .copyWith(fontFamily: effectiveAppFont),
                );
                // Apply as default family to all text in ThemeData
                return base.copyWith(
                  textTheme: apply(base.textTheme),
                  primaryTextTheme: apply(base.primaryTextTheme),
                  appBarTheme: appBar,
                );
              }

              final themedLight = applyAppFont(light);
              final themedDark = applyAppFont(dark);
              // Log top-level colors likely used by widgets (card/bg/shadow approximations)
              // debugPrint('[Theme/App] Light scaffoldBg=${light.colorScheme.surface.value.toRadixString(16)} card≈${light.colorScheme.surface.value.toRadixString(16)} shadow=${light.colorScheme.shadow.value.toRadixString(16)}');
              // debugPrint('[Theme/App] Dark scaffoldBg=${dark.colorScheme.surface.value.toRadixString(16)} card≈${dark.colorScheme.surface.value.toRadixString(16)} shadow=${dark.colorScheme.shadow.value.toRadixString(16)}');
              return MaterialApp(
                debugShowCheckedModeBanner: false,
                title: 'Cuplivo',
                navigatorKey: rootNavigatorKey,
                // App UI language; null = follow system (respects iOS per-app language)
                locale: settings.appLocaleForMaterialApp,
                supportedLocales: AppLocalizations.supportedLocales,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                theme: themedLight,
                darkTheme: themedDark,
                themeMode: settings.themeMode,
                navigatorObservers: <NavigatorObserver>[routeObserver],
                home: RestoreOutcomeNotice(
                  outcome: restoreOutcome,
                  child: _selectHome(safeChat),
                ),
                builder: (ctx, child) {
                  final appTheme = Theme.of(ctx);
                  final bright = appTheme.brightness;
                  final overlay = bright == Brightness.dark
                      ? const SystemUiOverlayStyle(
                          statusBarColor: Colors.transparent,
                          statusBarIconBrightness: Brightness.light,
                          statusBarBrightness: Brightness.dark,
                          systemNavigationBarColor: Colors.transparent,
                          systemNavigationBarIconBrightness: Brightness.light,
                          systemNavigationBarDividerColor: Colors.transparent,
                          systemNavigationBarContrastEnforced: false,
                        )
                      : const SystemUiOverlayStyle(
                          statusBarColor: Colors.transparent,
                          statusBarIconBrightness: Brightness.dark,
                          statusBarBrightness: Brightness.light,
                          systemNavigationBarColor: Colors.transparent,
                          systemNavigationBarIconBrightness: Brightness.dark,
                          systemNavigationBarDividerColor: Colors.transparent,
                          systemNavigationBarContrastEnforced: false,
                        );
                  // Ensure localized defaults (assistants and chat default title) after first frame
                  if (!_didEnsureAssistants) {
                    _didEnsureAssistants = true;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      try {
                        ctx.read<AssistantProvider>().ensureDefaults(ctx);
                      } catch (_) {}
                      // Separate tries: a failure in one must not leave the
                      // other unset for the rest of the process.
                      try {
                        final l10n = AppLocalizations.of(ctx)!;
                        ctx.read<ChatService>().setPlaceholderTitles(
                          conversation:
                              l10n.chatServiceDefaultConversationTitle,
                          titles: localizedPlaceholderTitles(),
                        );
                      } catch (_) {}
                      try {
                        final chat = ctx.read<ChatService>();
                        // A group's summary must keep its voices apart.
                        chat.compressionLabelOf =
                            GroupTranscript.compressionLabel(
                              chat: chat,
                              assistants: ctx.read<AssistantProvider>(),
                            );
                      } catch (_) {}
                      try {
                        ctx.read<UserProvider>().setDefaultNameIfUnset(
                          AppLocalizations.of(ctx)!.userProviderDefaultUserName,
                        );
                      } catch (_) {}
                    });
                  }
                  if (!_didOpenHarnessAtLaunch) {
                    _didOpenHarnessAtLaunch = true;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      unawaited(_openHarnessAtLaunch(ctx));
                    });
                  }
                  if (!_didWireWorkspace) {
                    _didWireWorkspace = true;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      _wireWorkspaceServices(ctx);
                    });
                  }
                  if (!_didWireSyncReloaders) {
                    _didWireSyncReloaders = true;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      _wireSyncReloaders(ctx);
                    });
                  }

                  // Sync starts with the app. A device that has paired before
                  // brings its listener up now; a device that never did stays
                  // idle until the panel or the pairing dialog asks for it, so
                  // opening the app is not an opt-in to a relay registration.
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    try {
                      unawaited(ctx.read<SyncProvider>().start());
                    } catch (_) {}
                  });

                  // Desktop tray + close behaviour (minimize to tray) sync
                  final l10n = AppLocalizations.of(ctx);
                  if (l10n != null) {
                    final backgroundSettings = ctx.watch<SettingsProvider>();
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (!ctx.mounted) return;
                      final coordinator = MobileBackgroundCoordinator.instance;
                      coordinator.pauseSpeech = () async {
                        final tts = ctx.read<TtsProvider>();
                        if (tts.playbackState.isActive || tts.isSpeaking) {
                          await tts.pause();
                        }
                      };
                      unawaited(
                        coordinator.configureFromSettings(
                          backgroundSettings,
                          l10n,
                          overlayProgressColor: appTheme.colorScheme.primary,
                        ),
                      );
                    });
                    WidgetsBinding.instance.addPostFrameCallback((_) async {
                      try {
                        final isDesktop =
                            !kIsWeb &&
                            (defaultTargetPlatform == TargetPlatform.windows ||
                                defaultTargetPlatform == TargetPlatform.macOS ||
                                defaultTargetPlatform == TargetPlatform.linux);
                        if (!isDesktop) return;
                        final sp = ctx.read<SettingsProvider>();
                        await sp.loaded;
                        final tray = DesktopTrayController.instance;
                        await tray.syncFromSettings(
                          l10n,
                          showTray: sp.desktopShowTray,
                          minimizeToTrayOnClose:
                              sp.desktopMinimizeToTrayOnClose,
                        );
                        if (DesktopStartupService.finishLaunch(
                          hideToTray: sp.desktopAutostartHidden,
                          trayReady:
                              sp.desktopShowTray &&
                              tray.isReady &&
                              (!DesktopStartupService.deferWindow ||
                                  await DesktopStartupService.hasTrayHost()),
                        )) {
                          await windowManager.show();
                          await windowManager.focus();
                        }
                      } catch (_) {
                        if (DesktopStartupService.deferWindow) {
                          await _showStartupWindow();
                        }
                      }
                    });
                  }

                  final appWithOverlays = FloatingIpadPadding(
                    child: LocalSnapshotScheduler(
                      child: ExternalBackupAutoScheduler(
                        child: UpdateRestartOverlay(
                          child: AppOverlays(
                            // An automatic sync that brings data announces
                            // itself wherever the user is; the announcer renders
                            // nothing of its own.
                            child: SyncArrivalAnnouncer(
                              child: PlatformUtils.isMobile
                                  ? SafeLaunchHost(
                                      child: PluginWebHost(
                                        child: child ?? const SizedBox.shrink(),
                                      ),
                                    )
                                  : PluginWebHost(
                                      child: child ?? const SizedBox.shrink(),
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                  final inputScope = DesktopImeConnection.wrap(appWithOverlays);
                  // Enforce app font as a default across the tree for Texts without explicit family
                  return AnnotatedRegion<SystemUiOverlayStyle>(
                    value: overlay,
                    child: effectiveAppFont == null
                        ? inputScope
                        : DefaultTextStyle.merge(
                            style: TextStyle(fontFamily: effectiveAppFont),
                            child: inputScope,
                          ),
                  );
                },
              );
            },
          );
        },
      ),
    );
  }
}

Widget _selectHome(SafeChatStart? safeChat) {
  // Mobile remains the default platform. Desktop is an added platform.
  if (kIsWeb) return const HomePage();
  final isDesktop =
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;
  return isDesktop ? const DesktopHomePage() : HomePage(safeChat: safeChat);
}

// Overrides logic is implemented within SettingsProvider now.
