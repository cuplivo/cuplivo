import 'dart:async';

import 'package:flutter/foundation.dart';

import 'plugin_data_store.dart';
import 'plugin_display_metrics.dart';
import 'plugin_manifest.dart';
import 'plugin_page_context.dart';
import 'plugin_tool_replies.dart';

/// The once-per-window rule for `cuplivo.ui.invalidate`.
///
/// The page may ask to be redrawn as often as it likes, but the host coalesces
/// those asks per plugin and slot: the first marks the slot dirty, the next
/// ones inside the window are answered `false`. A shared instance is what
/// makes the rule apply across every page a plugin has open, not just the one
/// that called. [now] is injectable so a test can advance the clock without
/// sleeping.
class PluginInvalidateThrottle {
  PluginInvalidateThrottle({
    this.window = const Duration(seconds: 2),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration window;
  final DateTime Function() _now;
  final Map<String, DateTime> _last = <String, DateTime>{};

  /// Whether this ask may mark the slot dirty now.
  bool accept(String pluginId, String slot) {
    final now = _now();
    final key = '$pluginId\u0000$slot';
    final last = _last[key];
    if (last != null && now.difference(last) < window) return false;
    _last[key] = now;
    return true;
  }
}

/// One host call a plugin may make.
typedef PluginCallHandler =
    Future<Map<String, Object?>> Function(Map<String, dynamic> payload);

/// A single kind a plugin can reach, and the capability it needs.
final class PluginOperation {
  const PluginOperation(
    this.capability,
    this.handler, {
    this.implemented = true,
  });

  /// `null` for calls that need no grant (`log`, `clock`).
  final String? capability;
  final PluginCallHandler handler;

  /// False for a frozen kind whose handler only answers `not implemented yet`.
  /// The creator prompt guard reads this flag instead of guessing from a name.
  final bool implemented;
}

/// The one place a plugin call is answered (I4).
///
/// Every kind the kernel can emit is in [operations]; a kind that is not listed
/// is refused rather than falling through to some other service. A listed kind
/// without its grant gets a denial the plugin can catch and show — never a
/// crash, never a silent empty result.
class PluginCapabilityGate {
  PluginCapabilityGate({
    required this.pluginId,
    required this.manifest,
    required this.store,
    void Function(String message)? log,
    this.complete,
    this.openPanel,
    this.locale,
    this.applyTheme,
    this.pageContext,
    this.grantedCapabilities,
    this.onInvalidate,
    this.invalidateThrottle,
  }) : _log = log ?? debugPrint;

  /// When non-null, only these capabilities are granted for this gate even when
  /// the manifest declares more.
  ///
  /// Creator mode's dry run passes `{storage}`: the draft may declare `http` or
  /// `llm`, and the page still gets a denial it can show, because a try must not
  /// reach the network or spend tokens before the user has approved anything.
  final Set<String>? grantedCapabilities;

  /// Takes one theme submission and returns why it was refused, or null.
  ///
  /// Injected because the gate must not know how styles are stored — and
  /// because a test can validate without a widget tree.
  final String? Function(Map<String, Object?> tokens)? applyTheme;

  final String pluginId;
  final PluginManifest manifest;
  final PluginDataStore store;
  final void Function(String message) _log;

  /// The page's own read-only context. Null for a page that is not anchored to
  /// a conversation/tool call; `cuplivo.context()` then returns an empty map
  /// rather than invented values.
  final PluginPageContext? Function()? pageContext;

  /// Asks the model behind one of the plugin's declared roles. Injected
  /// because the gate must not know how a request is made — and because a test
  /// can answer without a network. Null means this build has no model wired,
  /// which the plugin sees as a refusal rather than an empty answer.
  final Future<String?> Function(String pluginId, String prompt, String? role)?
  complete;

  /// Opens the plugin's own page, for an action that produced something worth
  /// looking at. Null in a surface with nowhere to push a page; an opener that
  /// returns false means this plugin has no page the surface can show. The
  /// result is not a fake success: the page gets a readable refusal instead.
  final bool Function()? openPanel;

  /// Marks one declared slot of this plugin dirty; the host redraws it on the
  /// next frame without reloading the page. Null when the surface has no slot
  /// host to tell.
  final void Function(String slot)? onInvalidate;

  /// The coalescing rule shared by every page of one plugin. Null means the
  /// caller does not ask for throttle (a throwaway dry-run gate); the runtimes
  /// the client creates always pass one.
  final PluginInvalidateThrottle? invalidateThrottle;

  /// The app's UI language, so a page can write its own copy in it.
  ///
  /// A function, not a value: the user can switch language without restarting,
  /// and a page reads it at every render. Null means nothing is wired; the
  /// clock then reports `en` rather than inventing a locale.
  final String Function()? locale;

  static const String _notImplemented = 'not implemented yet';

  /// kind → operation. Ordered by the Lua surface in `bootstrap.lua`, then the
  /// six capabilities frozen in round 4+5 whose Lua side lands next.
  late final Map<String, PluginOperation>
  operations = <String, PluginOperation>{
    'log': PluginOperation(null, (payload) async {
      _log('[$pluginId] ${payload['level']}: ${payload['message']}');
      return <String, Object?>{'ok': true, 'result': true};
    }),
    'clock': PluginOperation(null, (payload) async {
      final now = DateTime.now();
      final beijing = now.toUtc().add(const Duration(hours: 8));
      return <String, Object?>{
        'ok': true,
        'result': <String, Object?>{
          'now': now.toUtc().toIso8601String(),
          'epochMs': now.millisecondsSinceEpoch,
          // The sandbox has no `os`, so the host does the calendar maths:
          // a plugin that needs a day bucket or a billing hour never has to.
          'localDate':
              '${now.year.toString().padLeft(4, '0')}-'
              '${now.month.toString().padLeft(2, '0')}-'
              '${now.day.toString().padLeft(2, '0')}',
          'localOffsetMinutes': now.timeZoneOffset.inMinutes,
          // The host already knows the system text scale; a page that guesses
          // it from a CSS breakpoint gets it wrong on accessibility sizes.
          'textScale': PluginDisplayMetrics.textScale,
          'beijingHour': beijing.hour,
          'beijingMinute': beijing.minute,
          'beijingWeekday': beijing.weekday,
          // A plugin page renders its own copy; the app's language is the one
          // thing only the host knows. Same call as the calendar, because a
          // page that draws text needs both at the same moment.
          'locale': locale?.call() ?? 'en',
        },
      };
    }),
    'context': PluginOperation(null, (payload) async {
      final context = pageContext?.call();
      final json = <String, Object?>{...?context?.toJson()};
      // Whether a tool call is blocked on this page right now. The page needs
      // it to know the difference between "your move" and "the model is only
      // showing you the board": only the first may be answered.
      final callId = context?.callId;
      if (context != null && callId != null && callId.isNotEmpty) {
        json['waiting'] = PluginToolReplies.instance.isWaiting(
          context.conversationId,
          callId,
        );
      }
      return <String, Object?>{'ok': true, 'result': json};
    }),
    'store': PluginOperation(PluginCapabilities.storage, _storeCall),
    'http': _todoOperation(PluginCapabilities.http, 'http'),
    // The generic channel the prelude already exposes as `cuplivo.ui(action,
    // payload)`. Every action it accepts is a door the plugin can knock on, so
    // the list is short and named.
    'ui': PluginOperation(PluginCapabilities.footer, (payload) async {
      final action = payload['action']?.toString() ?? '';
      if (action == 'open_panel') {
        if (manifest.ui.isEmpty) {
          return <String, Object?>{
            'ok': false,
            'error': 'plugin $pluginId has no page to open',
          };
        }
        final open = openPanel;
        if (open == null) {
          return <String, Object?>{
            'ok': false,
            'error': 'no panel opener on this surface',
          };
        }
        if (!open()) {
          return <String, Object?>{
            'ok': false,
            'error': 'this surface has no page opener for the plugin',
          };
        }
        return <String, Object?>{'ok': true, 'result': true};
      }
      if (action == 'invalidate') {
        final slot = payload['slot']?.toString() ?? '';
        if (!manifest.slots.any((spec) => spec.slot == slot)) {
          return <String, Object?>{
            'ok': false,
            'error': 'slot "$slot" is not declared by this plugin',
          };
        }
        if (!PluginSlotNames.sessionSlots.contains(slot)) {
          return <String, Object?>{
            'ok': false,
            'error':
                'slot "$slot" has no host redraw consumer; invalidate works '
                'only for the three session slots',
          };
        }
        final throttle = invalidateThrottle;
        if (throttle != null && !throttle.accept(pluginId, slot)) {
          // The slot is already dirty from an ask inside the window; the
          // page did nothing wrong, so this is a quiet "nothing new".
          return <String, Object?>{'ok': true, 'result': false};
        }
        final invalidate = onInvalidate;
        if (invalidate == null) {
          return <String, Object?>{
            'ok': false,
            'error': 'no surface to invalidate on this page',
          };
        }
        invalidate(slot);
        return <String, Object?>{'ok': true, 'result': true};
      }
      return <String, Object?>{
        'ok': false,
        'error': 'unknown ui action: $action',
      };
    }),
    'ui.footer': _todoOperation(PluginCapabilities.footer, 'ui.footer'),
    'providers.list': _todoOperation(
      PluginCapabilities.providers,
      'providers.list',
    ),
    'providers.balance': _todoOperation(
      PluginCapabilities.providers,
      'providers.balance',
    ),
    'usage.summary': _todoOperation(PluginCapabilities.usage, 'usage.summary'),
    // The first capability that spends the user's tokens: one prompt in, one
    // answer out, on the model the user bound to the role the plugin names.
    'llm.generate': PluginOperation(PluginCapabilities.llm, (payload) async {
      final prompt = payload['prompt'];
      if (prompt is! String || prompt.trim().isEmpty) {
        return <String, Object?>{'ok': false, 'error': 'prompt is empty'};
      }
      // A role the manifest never declared cannot be bound to a model, so
      // refusing it here is what keeps `llm.roles` the one authority.
      final role = payload['role']?.toString();
      if (role == null || role.isEmpty) {
        return <String, Object?>{'ok': false, 'error': 'role is required'};
      }
      if (!manifest.modelRoles.any((spec) => spec.id == role)) {
        return <String, Object?>{
          'ok': false,
          'error': 'role "$role" is not declared in llm.roles',
        };
      }
      final model = complete;
      if (model == null) {
        return <String, Object?>{
          'ok': false,
          'error': 'no model is configured on this device',
        };
      }
      try {
        final answer = await model(pluginId, prompt, role);
        if (answer == null) {
          return <String, Object?>{
            'ok': false,
            'error': 'the "$role" role has no model',
          };
        }
        return <String, Object?>{'ok': true, 'result': answer};
      } catch (error) {
        return <String, Object?>{'ok': false, 'error': '$error'};
      }
    }),

    // Frozen in round 4+5; the Lua side is added next, the gate is here first so
    // nothing else can start answering these kinds in the meantime.
    'chat.count': _todoOperation(PluginCapabilities.chatRead, 'chat.count'),
    'chat.send': _todoOperation(PluginCapabilities.chatWrite, 'chat.send'),
    'chat.rewrite': _todoOperation(
      PluginCapabilities.chatWrite,
      'chat.rewrite',
    ),
    // The page answers the call that is blocking on it (round A11g). No
    // capability gates it: this is not a new door onto the app — it finishes a
    // call the model already made and the user already answered by acting on
    // the page. The page could not name another call if it wanted to: the
    // address is its own `pageContext`, which the host wrote.
    'tool.reply': PluginOperation(null, (payload) async {
      final context = pageContext?.call();
      if (context == null || (context.callId ?? '').isEmpty) {
        return <String, Object?>{
          'ok': false,
          'error': 'this page is not answering a tool call',
        };
      }
      final body = payload['payload'];
      if (body is! Map) {
        return <String, Object?>{
          'ok': false,
          'error': 'reply needs an object payload',
        };
      }
      return PluginToolReplies.instance.reply(
        conversationId: context.conversationId,
        callId: context.callId,
        pluginId: pluginId,
        payload: Map<String, Object?>.from(body),
      );
    }),
    'events.subscribe': PluginOperation(PluginCapabilities.events, (
      payload,
    ) async {
      final event = payload['event']?.toString();
      if (event != 'generated') {
        return <String, Object?>{
          'ok': false,
          'error': 'unknown event "${event ?? ''}"',
        };
      }
      if (!manifest.has(PluginCapabilities.usage)) {
        return <String, Object?>{
          'ok': false,
          'error': 'generated requires the "usage" capability',
        };
      }
      return <String, Object?>{
        'ok': true,
        'result': <String, Object?>{
          'event': event,
          'content': manifest.has(PluginCapabilities.chatRead),
        },
      };
    }),
    'notify.show': _todoOperation(PluginCapabilities.notify, 'notify.show'),
    'secret.has': _todoOperation(PluginCapabilities.secrets, 'secret.has'),
    'secret.set': _todoOperation(PluginCapabilities.secrets, 'secret.set'),
    'theme.apply': PluginOperation(PluginCapabilities.theme, (payload) async {
      final tokens = payload['tokens'];
      if (tokens is! Map) {
        return <String, Object?>{
          'ok': false,
          'error': 'tokens must be an object',
        };
      }
      final apply = applyTheme;
      if (apply == null) {
        return <String, Object?>{
          'ok': false,
          'error': 'themes are not wired on this surface',
        };
      }
      final refusal = apply(tokens.cast<String, Object?>());
      if (refusal != null) {
        // A refusal names the plugin: otherwise the user reads "theme rejected"
        // and cannot tell which one to switch off.
        return <String, Object?>{
          'ok': false,
          'error': 'plugin $pluginId: $refusal',
        };
      }
      return <String, Object?>{'ok': true, 'result': true};
    }),
  };

  /// The kinds a creator prompt may promise: everything whose handler is real.
  Set<String> get implementedKinds => <String>{
    for (final entry in operations.entries)
      if (entry.value.implemented) entry.key,
  };

  /// The frozen kinds whose handler answers `not implemented yet`.
  Set<String> get todoKinds => <String>{
    for (final entry in operations.entries)
      if (!entry.value.implemented) entry.key,
  };

  /// Answers one `cuplivo.host_call`. Never throws for a plugin-side reason.
  Future<Map<String, Object?>> call(
    String kind,
    Map<String, dynamic> payload,
  ) async {
    final operation = operations[kind];
    if (operation == null) {
      return <String, Object?>{'ok': false, 'error': 'unknown call "$kind"'};
    }
    final capability = operation.capability;
    if (capability != null) {
      if (!manifest.has(capability)) {
        return <String, Object?>{
          'ok': false,
          'error': 'denied: "$kind" requires the "$capability" capability',
        };
      }
      final granted = grantedCapabilities;
      if (granted != null && !granted.contains(capability)) {
        return <String, Object?>{
          'ok': false,
          'error': 'denied: "$kind" is not granted in a dry run',
        };
      }
    }
    try {
      return await operation.handler(payload);
    } catch (error) {
      return <String, Object?>{'ok': false, 'error': 'failed: $error'};
    }
  }

  /// The `storage` capability: JSON documents under the plugin's data folder.
  Future<Map<String, Object?>> _storeCall(Map<String, dynamic> payload) async {
    final op = payload['op'];
    // One line per store call, with what it asked for: a page stuck on its
    // loading line can be either "the call never arrived" or "the host never
    // answered", and this is the only place that can tell the two apart.
    _log('store $op ${payload['key']}');
    switch (op) {
      case 'get':
        final key = _key(payload);
        return <String, Object?>{'ok': true, 'result': await store.read(key)};
      case 'set':
        final key = _key(payload);
        await store.write(key, payload['value']);
        return <String, Object?>{'ok': true, 'result': true};
      case 'delete':
        final key = _key(payload);
        await store.delete(key);
        return <String, Object?>{'ok': true, 'result': true};
      case 'list':
        return <String, Object?>{'ok': true, 'result': await store.list()};
      default:
        return <String, Object?>{
          'ok': false,
          'error': 'store needs op get|set|delete|list',
        };
    }
  }

  static String _key(Map<String, dynamic> payload) {
    final key = payload['key'];
    if (key is! String || key.isEmpty) {
      throw const FormatException('store needs a key');
    }
    return key;
  }

  static PluginOperation _todoOperation(String capability, String kind) {
    return PluginOperation(capability, _todo(kind), implemented: false);
  }

  static PluginCallHandler _todo(String kind) {
    return (payload) async => <String, Object?>{
      'ok': false,
      'error': '$_notImplemented: $kind',
    };
  }
}
