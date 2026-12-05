import 'dart:async';

import 'package:flutter/foundation.dart'
    show
        TargetPlatform,
        debugPrint,
        defaultTargetPlatform,
        kIsWeb,
        visibleForTesting;
import 'package:flutter/services.dart';

import '../../utils/platform_utils.dart';
import '../models/assistant.dart';
import '../models/conversation.dart';
import 'in_process_proactive_care_scheduler.dart';
import 'ios_proactive_care_scheduler.dart';
import 'notification_service.dart';
import 'proactive_care_conversation_policy.dart';

/// Cross-platform proactive-care alarm & scheduling service facade.
///
/// Care is a consumer of Kelivo's scheduled-task layer: every platform's
/// trigger is the one upstream already owns for that platform.
/// Native Android owner: `android/.../scheduled/ProactiveCareAlarms.kt` over
/// MethodChannel `app.proactive_care_alarms` (Kelivo has no in-app executor on
/// Android, so neither has care).
/// Desktop owner: [InProcessProactiveCareScheduler] with system power
/// sleep/wake tracking (the platform where care is the primary trigger).
/// iOS owner: [InProcessProactiveCareScheduler] while the app is alive (the
/// same in-app executor role Kelivo's own iOS scheduler runs due tasks with),
/// backed by `IosProactiveCareScheduler`'s arrival notification for a
/// suspended or dead app.
class ProactiveCareAlarmService {
  ProactiveCareAlarmService._();

  static const MethodChannel _channel = MethodChannel(
    'app.proactive_care_alarms',
  );

  static bool get isSupported => !kIsWeb;

  /// Platform checks read `defaultTargetPlatform` (the tree's shared pattern)
  /// so the Android branch stays unit-testable off-device.
  static bool get _isDesktopTarget => !kIsWeb && PlatformUtils.isDesktopTarget;
  static bool get _isAndroidTarget =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static bool get _isIOSTarget =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  /// Localized line for the iOS arrival notification, wired at startup. iOS
  /// cannot generate the letter while the app is suspended, so the
  /// notification announces it and the letter is delivered by the in-app
  /// executor or the start/resume catch-up.
  static String? Function()? proactiveCareArrivalBodyResolver;

  static InProcessProactiveCareScheduler? _desktopScheduler;

  /// The platforms whose upstream counterpart is an in-app executor: desktop
  /// (primary owner) and iOS (foreground executor). Android deliberately has
  /// none — Kelivo's own Android scheduled tasks run through the native exact
  /// alarm only, so care consumes that and nothing else.
  static InProcessProactiveCareScheduler? _inProcessScheduler;
  static IosProactiveCareScheduler? _iosScheduler;

  static IosProactiveCareScheduler _ensureIosScheduler() =>
      _iosScheduler ??= IosProactiveCareScheduler(
        arrivalBodyResolver: () => proactiveCareArrivalBodyResolver?.call(),
      );

  @visibleForTesting
  static IosProactiveCareScheduler? get iosScheduler => _iosScheduler;

  @visibleForTesting
  static void setIosSchedulerForTesting(IosProactiveCareScheduler? scheduler) {
    _iosScheduler = scheduler;
  }

  /// The in-app trigger: primary owner on desktop, foreground executor on iOS.
  /// Created lazily so nothing polls before the app wired its fire handler.
  static InProcessProactiveCareScheduler _ensureInProcessScheduler() =>
      _inProcessScheduler ??= InProcessProactiveCareScheduler();

  @visibleForTesting
  static InProcessProactiveCareScheduler? get desktopScheduler =>
      _desktopScheduler;

  @visibleForTesting
  static void setDesktopSchedulerForTesting(
    InProcessProactiveCareScheduler? scheduler,
  ) {
    _desktopScheduler = scheduler;
  }

  /// Foreground executor for iOS: while the process is alive it delivers a due
  /// letter even when the arrival notification was suppressed because the app
  /// was already in the foreground. Created on [attach] only, so nothing starts
  /// polling before the app wired its fire handler. Null on every other
  /// platform, Android included.
  @visibleForTesting
  static InProcessProactiveCareScheduler? get inProcessScheduler =>
      _inProcessScheduler;

  @visibleForTesting
  static void setInProcessSchedulerForTesting(
    InProcessProactiveCareScheduler? scheduler,
  ) {
    _inProcessScheduler = scheduler;
  }

  /// Whether this build runs the iOS branch (read from `defaultTargetPlatform`
  /// so tests can target it off-device).
  static bool get isIosTarget => _isIOSTarget;

  /// iOS: whether the last arrival-notification arm was accepted, or null when
  /// this process never armed one. Diagnostic mirror, like
  /// [exactAlarmsPermitted].
  static bool? get iosArrivalAccepted => _iosScheduler?.arrivalAccepted;

  /// iOS: ask for notification authorization now, and re-arm the letters once
  /// it is granted. Callers own the moment — switching care on is a user
  /// gesture, which is when iOS wants to be asked.
  ///
  /// [rearm] is not optional bookkeeping: the arm that reveals a missing grant
  /// was refused, and the adapter will not register an arrival notification
  /// without authorization, so a grant alone leaves the letters with no
  /// notification until the next unrelated re-arm.
  static Future<bool> requestIosNotificationPermission({
    required Future<void> Function() rearm,
  }) async {
    if (!_isIOSTarget) return false;
    return _requestIosGrant(rearm);
  }

  /// iOS: the grant care needs, asked for at the one moment it is knowable and
  /// useful — this process armed at least one arrival notification and the
  /// adapter refused it (no grant, or a full queue). Returns true when a grant
  /// is now held. No-op on every other platform, and before an arm has run.
  static Future<bool> ensureIosArrivalPermission({
    required Future<void> Function() rearm,
  }) async {
    if (!_isIOSTarget) return false;
    final scheduler = _iosScheduler;
    if (scheduler == null || !scheduler.hasSchedules) return false;
    if (scheduler.arrivalAccepted == true) return true;
    return _requestIosGrant(rearm);
  }

  /// The one place a granted authorization turns back into armed letters.
  static Future<bool> _requestIosGrant(Future<void> Function() rearm) async {
    final granted = await _ensureIosScheduler().requestPermission();
    if (granted) await rearm();
    return granted;
  }

  /// Android only: whether the system lets this app schedule exact alarms, as
  /// reported by the native owner (the same fact Kelivo's scheduled-task
  /// surface reports). Null until the native side has answered.
  ///
  /// Diagnostic mirror only — the readiness UI reads
  /// `AndroidProactiveCareSettingsService`, which queries the grant itself.
  static bool? exactAlarmsPermitted;

  @visibleForTesting
  static void resetExactAlarmStatusForTesting() => exactAlarmsPermitted = null;

  static void _absorbExactAlarmStatus(Object? reply) {
    if (reply is Map && reply['exactAlarms'] is bool) {
      exactAlarmsPermitted = reply['exactAlarms'] as bool;
    }
  }

  /// Stable conversation-owned id shared by the alarm and the letter
  /// notification (FNV-1a over the id, 31-bit space).
  static int alarmIdFor(String conversationId) =>
      NotificationService.proactiveCareIdFor(conversationId);

  /// Eligible schedules that still lie in the future, for re-arming after a
  /// reboot, a time change or an alarm-permission grant.
  @visibleForTesting
  static List<ProactiveCareConversationTarget> pendingForReschedule({
    required List<Conversation> conversations,
    required List<Assistant> assistants,
    DateTime? now,
  }) => ProactiveCareConversationPolicy.pending(
    conversations: conversations,
    assistants: assistants,
    now: now,
  );

  /// Why the re-arm dropped future schedules, in the order the reasons are
  /// declared. Each count is one reason, so a deliberate "off" never reads as a
  /// dead letter.
  static String _omittedSummary(
    Map<ProactiveCareScheduleOmission, int> omitted,
  ) {
    String label(ProactiveCareScheduleOmission reason) => switch (reason) {
      ProactiveCareScheduleOmission.ownerless => 'no owner',
      ProactiveCareScheduleOmission.ownerGone => 'owner assistant gone',
      ProactiveCareScheduleOmission.switchedOff => 'care switched off',
      ProactiveCareScheduleOmission.archived => 'conversation archived',
    };
    return [
      for (final reason in ProactiveCareScheduleOmission.values)
        if (omitted[reason] case final count?) '$count ${label(reason)}',
    ].join(', ');
  }

  /// Installs the fire handler and marks the Dart side ready. Every fire is
  /// forwarded to [onFire]; once it settles (success or failure) the native
  /// scheduled run is completed so the foreground service can stop.
  static Future<void> attach(
    Future<void> Function(String conversationId, DateTime expectedAt) onFire,
  ) async {
    if (!isSupported) return;

    if (_isDesktopTarget) {
      _desktopScheduler ??= InProcessProactiveCareScheduler();
      await _desktopScheduler!.attach(onFire);
      return;
    }

    if (_isIOSTarget) {
      // Same foreground-executor contract as Android, and the same in-app
      // executor Kelivo's own iOS scheduler runs due work with: while the app
      // is alive the letter is generated here; the arrival notification stays
      // the fallback for a suspended or dead app.
      await _ensureInProcessScheduler().attach(onFire);
      await _ensureIosScheduler().attach(onFire);
      return;
    }

    if (_isAndroidTarget) {
      // Android consumes the native exact alarm only: Kelivo's own Android
      // scheduled tasks have no in-app executor either, so care must not add a
      // second trigger (and a permanent 1 s poll) of its own.
      await installFireHandler();
      _fireHandler = onFire;
      final queued = List.of(_pendingFires);
      _pendingFires.clear();
      for (final fire in queued) {
        debugPrint(
          '[ProactiveCare] fire drained to the handler: '
          '${fire.conversationId} @ ${fire.expectedAt}',
        );
        // Not awaited: this runs on the app's startup path, and a letter is a
        // model round trip. The native run stays open until its `done` ack.
        unawaited(_runFire(onFire, fire.conversationId, fire.expectedAt));
      }
    }
  }

  /// Fires the native owner handed over before the app's delivery handler was
  /// attached. A fire only arrives this early when a killed process is woken by
  /// its letter alarm: the foreground service boots the whole app, and the
  /// hand-off must not be lost while that boot finishes.
  static final List<({String conversationId, DateTime expectedAt})>
  _pendingFires = [];

  static Future<void> Function(String conversationId, DateTime expectedAt)?
  _fireHandler;
  static bool _fireHandlerInstalled = false;

  /// Answers the native `ready` handshake from the Dart entrypoint.
  ///
  /// The native owner dispatches a fire only to a listener that said `ready`,
  /// and the listener used to be installed at the end of the home page's
  /// startup. A letter that wakes a dead process therefore waited for the whole
  /// UI, and a fire that waited too long was released by the native deadline —
  /// leaving the letter to the next resume, which is the "killed app never
  /// gets its letter" report. Calling this from `main()` answers the handshake
  /// as soon as the isolate runs; fires that arrive before [attach] are queued
  /// and handed to the first handler that attaches, so the hand-off depends on
  /// the entrypoint rather than on the UI finishing its start.
  static Future<void> installFireHandler() async {
    if (!isSupported || !_isAndroidTarget || _fireHandlerInstalled) return;
    _fireHandlerInstalled = true;
    _channel.setMethodCallHandler(_handleAndroidCall);
    try {
      await _channel.invokeMethod<void>('ready');
      debugPrint('[ProactiveCare] native handshake ready');
    } catch (e) {
      debugPrint('[ProactiveCare] ready failed: $e');
    }
  }

  static Future<Object?> _handleAndroidCall(MethodCall call) async {
    if (call.method != 'fire') return null;
    final args = Map<Object?, Object?>.from(call.arguments as Map);
    final conversationId = args['conversationId'];
    final dueAtMillis = args['dueAt'];
    if (conversationId is! String || dueAtMillis is! int) {
      debugPrint('[ProactiveCare] invalid fire payload: $args');
      return null;
    }
    final expectedAt = DateTime.fromMillisecondsSinceEpoch(dueAtMillis);
    debugPrint('[ProactiveCare] native fire: $conversationId @ $expectedAt');
    final handler = _fireHandler;
    if (handler == null) {
      _pendingFires.add((
        conversationId: conversationId,
        expectedAt: expectedAt,
      ));
      debugPrint(
        '[ProactiveCare] fire queued for the delivery handler: $conversationId',
      );
      return null;
    }
    await _runFire(handler, conversationId, expectedAt);
    return null;
  }

  static Future<void> _runFire(
    Future<void> Function(String conversationId, DateTime expectedAt) handler,
    String conversationId,
    DateTime expectedAt,
  ) async {
    try {
      await handler(conversationId, expectedAt);
    } catch (e, st) {
      debugPrint('[ProactiveCare] fire handling failed: $e\n$st');
    } finally {
      await _completeRun(conversationId);
    }
  }

  /// Fires held for a handler that has not attached yet, in arrival order.
  @visibleForTesting
  static int get pendingFireCount => _pendingFires.length;

  /// Drops the Android listener and any fire it was holding. Tests need this
  /// because the listener is process-wide state.
  @visibleForTesting
  static void resetFireHandlerForTesting() {
    _fireHandler = null;
    _pendingFires.clear();
    _fireHandlerInstalled = false;
    _channel.setMethodCallHandler(null);
  }

  static Future<void> detach() async {
    if (!isSupported) return;
    if (_desktopScheduler != null) {
      await _desktopScheduler!.detach();
    }
    if (_inProcessScheduler != null) {
      await _inProcessScheduler!.detach();
    }
    if (_iosScheduler != null) {
      await _iosScheduler!.detach();
    }
    if (_isAndroidTarget) {
      _fireHandler = null;
      _pendingFires.clear();
      _fireHandlerInstalled = false;
      try {
        _channel.setMethodCallHandler(null);
      } catch (_) {}
    }
    exactAlarmsPermitted = null;
  }

  static Future<void> _completeRun(String conversationId) async {
    try {
      await _channel.invokeMethod<void>('done', {
        'conversationId': conversationId,
      });
    } catch (e) {
      debugPrint('[ProactiveCare] done failed: $e');
    }
  }

  /// Arms or cancels the conversation's one-shot alarm according to its
  /// persisted schedule and eligibility. Past times are cancelled (the
  /// start/resume catch-up delivers them instead). A null [assistant]
  /// (deleted owner, resolver unwired) counts as ineligible.
  static Future<void> sync({
    required Conversation conversation,
    required Assistant? assistant,
  }) async {
    if (!isSupported) return;

    if (_isDesktopTarget) {
      _desktopScheduler ??= InProcessProactiveCareScheduler();
      await _desktopScheduler!.sync(
        conversation: conversation,
        assistant: assistant,
      );
      return;
    }

    if (_isIOSTarget) {
      // The in-app executor only exists once the app attached its fire
      // handler; mirroring into a null scheduler is a no-op.
      await _inProcessScheduler?.sync(
        conversation: conversation,
        assistant: assistant,
      );
      await _ensureIosScheduler().sync(
        conversation: conversation,
        assistant: assistant,
      );
      return;
    }

    if (_isAndroidTarget) {
      try {
        final at =
            assistant != null &&
                ProactiveCareConversationPolicy.isEligible(
                  conversation,
                  assistant,
                )
            ? conversation.proactiveCareNextMessageAt
            : null;
        if (at == null || !at.isAfter(DateTime.now())) {
          debugPrint('[ProactiveCare] alarm cancel: ${conversation.id}');
          await cancelFor(conversation.id);
          return;
        }
        debugPrint('[ProactiveCare] alarm arm: ${conversation.id} @ $at');
        final reply = await _channel.invokeMethod<Object?>('sync', {
          'conversationId': conversation.id,
          'dueAt': at.millisecondsSinceEpoch,
        });
        _absorbExactAlarmStatus(reply);
        if (exactAlarmsPermitted == false) {
          debugPrint(
            '[ProactiveCare] exact alarm not permitted; '
            '${conversation.id} only fires while the app is alive',
          );
        }
      } catch (e) {
        debugPrint('[ProactiveCare] alarm sync failed: $e');
      }
    }
  }

  static Future<void> cancelFor(String conversationId) async {
    if (!isSupported) return;

    if (_isDesktopTarget) {
      await _desktopScheduler?.cancelFor(conversationId);
      return;
    }

    if (_isIOSTarget) {
      await _inProcessScheduler?.cancelFor(conversationId);
      await _iosScheduler?.cancelFor(conversationId);
      return;
    }

    if (_isAndroidTarget) {
      try {
        await _channel.invokeMethod<void>('cancel', {
          'conversationId': conversationId,
        });
      } catch (e) {
        debugPrint('[ProactiveCare] alarm cancel failed: $e');
      }
    }
  }

  /// Re-arms every pending future schedule (app start, app resume, alarm
  /// permission granted, restore import). This only *consumes* the upstream
  /// re-arm API — it never owns timing itself on Android.
  ///
  /// Every platform's re-arm is a replace-all: the native registry cancels
  /// whatever the payload omits and the in-process mirror clears and refills. A
  /// partial snapshot would therefore cancel letters it simply cannot see, so
  /// [assistantStoreLoaded] is the caller's guarantee that the owner store has
  /// finished loading. Only under that guarantee does an unresolved owner mean
  /// the assistant is genuinely gone; a caller that cannot make it must not
  /// call this method. The conversation list is assumed to be the complete
  /// store as well — this call cannot detect a half-loaded chat cache, and that
  /// cache is empty or fully loaded by construction (ADR-0006).
  ///
  /// With it, a schedule whose owner is gone is dropped from this one payload —
  /// and its stale native alarm is cancelled with it — rather than vetoing
  /// every other pending letter: it can never be armed again, so it must not
  /// hold the healthy ones hostage. Past-due schedules are not part of this at
  /// all; [pendingForReschedule] only ever returns the future ones. Omissions
  /// are logged, because an unarmed letter nobody can see is the failure this
  /// guard was born from.
  static Future<void> rescheduleAll({
    required List<Conversation> conversations,
    required List<Assistant> assistants,
    required bool assistantStoreLoaded,
  }) async {
    if (!isSupported) return;

    if (!assistantStoreLoaded) {
      debugPrint(
        '[ProactiveCare] re-arm skipped: assistant store not loaded '
        '(${conversations.length} conversation(s))',
      );
      return;
    }

    final now = DateTime.now();
    final plan = ProactiveCareConversationPolicy.plan(
      conversations: conversations,
      assistants: assistants,
      now: now,
    );
    final pending = plan.pending;
    if (plan.omitted.isNotEmpty) {
      debugPrint(
        '[ProactiveCare] re-arm omits ${plan.omittedCount} future '
        'schedule(s): ${_omittedSummary(plan.omitted)}',
      );
    }

    if (_isDesktopTarget) {
      _desktopScheduler ??= InProcessProactiveCareScheduler();
      await _desktopScheduler!.rescheduleAll(
        conversations: conversations,
        assistants: assistants,
      );
      return;
    }

    if (_isIOSTarget) {
      await _inProcessScheduler?.rescheduleAll(
        conversations: conversations,
        assistants: assistants,
      );
      await _ensureIosScheduler().rescheduleAll(
        conversations: conversations,
        assistants: assistants,
      );
      return;
    }

    if (_isAndroidTarget) {
      try {
        debugPrint(
          '[ProactiveCare] re-arm ${pending.length} pending letter(s)',
        );
        final payload = [
          for (final target in pending)
            {
              'conversationId': target.conversation.id,
              'dueAt': target.expectedAt.millisecondsSinceEpoch,
            },
        ];
        final reply = await _channel.invokeMethod<Object?>('rescheduleAll', {
          'alarms': payload,
        });
        _absorbExactAlarmStatus(reply);
      } catch (e) {
        debugPrint('[ProactiveCare] alarm rescheduleAll failed: $e');
      }
    }
  }
}
