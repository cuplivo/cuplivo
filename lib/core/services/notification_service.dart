import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:window_manager/window_manager.dart';

import '../../utils/platform_utils.dart';

typedef ChatCompletionNotificationSender =
    Future<void> Function({
      required String conversationId,
      String? title,
      String? body,
    });

class NotificationService {
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static final StreamController<String> _conversationTapController =
      StreamController<String>.broadcast();
  static final StreamController<String> _scheduledRunTapController =
      StreamController<String>.broadcast();
  static String? _pendingScheduledRunId;
  static Stream<String> get scheduledRunTaps =>
      _scheduledRunTapController.stream;
  static String? takePendingScheduledRunId() {
    final id = _pendingScheduledRunId;
    _pendingScheduledRunId = null;
    return id;
  }

  // Null until the first attempt completes.
  static bool? _initialized;
  static Future<void>? _initialization;
  static String? _pendingConversationId;
  static final Map<String, String> _pendingMessageIds = {};
  static final Map<String, String> _pendingComposerText = {};
  static String? takePendingComposerText(String conversationId) =>
      _pendingComposerText.remove(conversationId);

  /// Retains a draft interrupted by navigation without reopening its chat.
  static void restorePendingComposerText(String conversationId, String text) {
    final pending = _pendingComposerText[conversationId];
    _pendingComposerText[conversationId] = pending == null
        ? text
        : '$text\n\n$pending';
  }

  static String? takePendingMessageId(String conversationId) =>
      _pendingMessageIds.remove(conversationId);
  static const String _chatCompletionPayloadPrefix = 'chat-complete:';
  static const String _proactiveCarePayloadPrefix = 'proactive-care:';
  static const String proactiveCareNotificationChannelId =
      'cuplivo_proactive_care';
  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'cuplivo_bg_chat_v2',
    'Chat Background',
    description: 'Notifications for chat generation status',
    importance: Importance.high,
    playSound: true,
  );

  static const AndroidNotificationChannel _proactiveCareChannel =
      AndroidNotificationChannel(
        proactiveCareNotificationChannelId,
        'Proactive Care',
        description: 'Proactive care messages from assistants',
        importance: Importance.high,
        playSound: true,
      );

  static Stream<String> get conversationTaps =>
      _conversationTapController.stream;

  /// Returns a notification target received before the home page subscribed.
  static String? takePendingConversationId() {
    final conversationId = _pendingConversationId;
    _pendingConversationId = null;
    return conversationId;
  }

  static Future<void> ensureInitialized() async {
    if (kIsWeb) return;
    if (_initialized == true) return;
    final existing = _initialization;
    if (existing != null) {
      await existing;
      return;
    }

    final initialization = _initialize();
    _initialization = initialization;
    try {
      await initialization;
    } catch (_) {
      _initialized = false;
      rethrow;
    } finally {
      if (identical(_initialization, initialization)) {
        _initialization = null;
      }
    }
  }

  static Future<void> _initialize() async {
    const darwin = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const init = InitializationSettings(
      android: AndroidInitializationSettings(
        '@drawable/ic_background_generation',
      ),
      iOS: darwin,
      macOS: darwin,
      linux: LinuxInitializationSettings(defaultActionName: 'Cuplivo'),
      windows: WindowsInitializationSettings(
        appName: 'Cuplivo',
        appUserModelId: 'com.cuplivo.cuplivo',
        guid: '12bca841-3421-4e09-8e47-1ed7f2c23911',
      ),
    );
    final result = await _plugin.initialize(
      settings: init,
      onDidReceiveNotificationResponse: _handleNotificationResponse,
    );
    // iOS and macOS return the permission request result. Deferring the
    // request at startup yields false even when permission is already granted.
    if (result == false &&
        defaultTargetPlatform != TargetPlatform.iOS &&
        defaultTargetPlatform != TargetPlatform.macOS) {
      throw StateError('Notification initialization failed');
    }

    // Create Android channel
    if (Platform.isAndroid) {
      final android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      if (android != null) {
        await android.createNotificationChannel(_channel);
        await android.createNotificationChannel(_proactiveCareChannel);
      }
    }
    _initialized = true;

    // Windows delivers even a cold-start tap through the callback. Its launch
    // details replay the same tap, which would open the conversation twice.
    if (defaultTargetPlatform == TargetPlatform.windows) return;

    try {
      final launchDetails = await _plugin.getNotificationAppLaunchDetails();
      if (launchDetails?.didNotificationLaunchApp == true) {
        final response = launchDetails?.notificationResponse;
        if (response != null) _handleNotificationResponse(response);
      }
    } catch (_) {}
  }

  static Future<bool> requestDesktopCompletionPermission() async {
    try {
      await ensureInitialized();
      if (defaultTargetPlatform != TargetPlatform.macOS) return true;
      final mac = _plugin
          .resolvePlatformSpecificImplementation<
            MacOSFlutterLocalNotificationsPlugin
          >();
      return await mac?.requestPermissions(alert: true, sound: true) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Ensure Android 13+ notifications permission is granted (no-op on lower versions/other platforms).
  static Future<bool> ensureAndroidNotificationsPermission() async {
    if (!Platform.isAndroid) return true;
    await ensureInitialized();
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android == null) return true;
    try {
      final enabled = await android.areNotificationsEnabled();
      if (enabled == true) return true;
    } catch (_) {}
    try {
      final ok = await android.requestNotificationsPermission();
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> showChatCompleted({
    required String conversationId,
    String? title,
    String? body,
  }) async {
    if (conversationId.trim().isEmpty) return;
    // A failed Windows registration retains a native callback. Retry when the
    // user enables notifications again, never on each background completion.
    if (defaultTargetPlatform == TargetPlatform.windows &&
        _initialized == false &&
        _initialization == null) {
      return;
    }
    await ensureInitialized();
    await _plugin.show(
      id: notificationIdForConversation(conversationId),
      title: title ?? 'Generation complete',
      body: body ?? 'Assistant reply has been generated',
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          importance: Importance.max,
          priority: Priority.max,
          playSound: true,
          enableVibration: true,
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.public,
          ticker: 'Cuplivo',
          styleInformation: BigTextStyleInformation(
            body ?? 'Assistant reply has been generated',
          ),
        ),
        iOS: const DarwinNotificationDetails(
          presentAlert: true,
          presentSound: true,
          threadIdentifier: 'cuplivo.chat-completion',
        ),
        macOS: const DarwinNotificationDetails(
          threadIdentifier: 'cuplivo.chat-completion',
        ),
        linux: const LinuxNotificationDetails(),
        windows: const WindowsNotificationDetails(),
      ),
      payload: '$_chatCompletionPayloadPrefix$conversationId',
    );
  }

  /// A proactive care ("Ta的来信") letter. Same routing as chat
  /// completion: tapping opens the conversation.
  static Future<void> showProactiveCareLetter({
    int? id,
    required String conversationId,
    required String title,
    required String body,
    String? largeIconPath,
  }) async {
    if (kIsWeb) return;
    if (conversationId.trim().isEmpty) return;
    await ensureInitialized();
    final style = BigTextStyleInformation(body);
    try {
      await _plugin.show(
        id: id ?? proactiveCareIdFor(conversationId),
        title: title,
        body: body,
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            _proactiveCareChannel.id,
            _proactiveCareChannel.name,
            channelDescription: _proactiveCareChannel.description,
            importance: Importance.max,
            priority: Priority.max,
            playSound: true,
            enableVibration: true,
            category: AndroidNotificationCategory.message,
            visibility: NotificationVisibility.public,
            ticker: 'Cuplivo',
            styleInformation: style,
            largeIcon: (largeIconPath == null || largeIconPath.isEmpty)
                ? null
                : FilePathAndroidBitmap(largeIconPath),
          ),
          iOS: const DarwinNotificationDetails(
            presentAlert: true,
            presentSound: true,
            threadIdentifier: 'cuplivo.proactive-care',
          ),
          macOS: const DarwinNotificationDetails(
            presentAlert: true,
            presentSound: true,
            threadIdentifier: 'cuplivo.proactive-care',
          ),
          linux: LinuxNotificationDetails(
            defaultActionName: 'Open conversation',
          ),
        ),
        payload: '$_proactiveCarePayloadPrefix$conversationId',
      );
    } catch (_) {}
  }

  static void _handleNotificationResponse(NotificationResponse response) {
    final runId = scheduledRunIdFromPayload(response.payload);
    if (runId != null) {
      if (_scheduledRunTapController.hasListener) {
        _scheduledRunTapController.add(runId);
      } else {
        _pendingScheduledRunId = runId;
      }
      return;
    }
    final conversationId = conversationIdFromPayload(response.payload);
    if (conversationId == null) return;
    openConversation(conversationId);
    if (PlatformUtils.isDesktop) unawaited(_revealDesktopWindow());
  }

  static Future<void> _revealDesktopWindow() async {
    try {
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {}
  }

  /// Also receives taps from the native ongoing notification, overlay and
  /// ActivityKit, and browser-to-chat draft requests. Keep the target until the
  /// home route has initialized. Composer text is only a draft, never a send.
  static void openConversation(
    String conversationId, {
    String? messageId,
    String? composerText,
  }) {
    if (messageId != null) _pendingMessageIds[conversationId] = messageId;
    if (conversationId.trim().isEmpty) return;
    if (composerText != null && composerText.trim().isNotEmpty) {
      final previous = _pendingComposerText[conversationId];
      _pendingComposerText[conversationId] = previous == null
          ? composerText
          : '$previous\n\n$composerText';
    }
    if (_conversationTapController.hasListener) {
      _conversationTapController.add(conversationId);
    } else {
      _pendingConversationId = conversationId;
    }
  }

  @visibleForTesting
  static String? conversationIdFromPayload(String? payload) {
    final conversationId = _conversationIdFromPrefixedPayload(
      payload,
      _chatCompletionPayloadPrefix,
    );
    if (conversationId != null) return conversationId;
    return _conversationIdFromPrefixedPayload(
      payload,
      _proactiveCarePayloadPrefix,
    );
  }

  static String? _conversationIdFromPrefixedPayload(
    String? payload,
    String prefix,
  ) {
    if (payload == null || !payload.startsWith(prefix)) {
      return null;
    }
    final conversationId = payload.substring(prefix.length).trim();
    return conversationId.isEmpty ? null : conversationId;
  }

  @visibleForTesting
  static String? scheduledRunIdFromPayload(String? payload) {
    const prefix = 'scheduled-task:';
    if (payload == null || !payload.startsWith(prefix)) return null;
    final id = payload.substring(prefix.length).trim();
    return id.isEmpty ? null : id;
  }

  static int _fnv1aId(String key, int baseId) {
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(key)) {
      hash = ((hash ^ byte) * 0x01000193) & 0x7fffffff;
    }
    return baseId + (hash % (0x7fffffff - baseId));
  }

  /// Stable per-conversation IDs let notifications from different chats
  /// coexist while a later completion in the same chat replaces the old one.
  @visibleForTesting
  static int notificationIdForConversation(String conversationId) =>
      _fnv1aId(conversationId, 10000);

  /// Stable conversation-owned id for proactive care letters. Kept in a
  /// distinct space from [notificationIdForConversation] so a letter never
  /// replaces (or is replaced by) a chat-completion notification of the
  /// same conversation.
  static int proactiveCareIdFor(String conversationId) =>
      _fnv1aId(conversationId, 30000);
}
