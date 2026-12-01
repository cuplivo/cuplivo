import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

// `wasd` exports its own `Exception` (Wasm exception handling); ours must stay
// the dart:core one.
import 'package:wasd/wasm.dart' hide Exception;
import 'package:flutter/foundation.dart';

/// Resolves one plugin → host call.
///
/// The runtime never inspects `kind` itself: the capability gate lives in the
/// caller, so every cross-boundary call passes the same choke point (I4).
typedef PluginHostCall =
    Future<Map<String, Object?>> Function(
      String kind,
      Map<String, dynamic> payload,
    );

/// One long-lived isolate and one long-lived Lua state per plugin.
///
/// The kernel keeps its `lua_State` between dispatches (round 2d, variant 乙):
/// [load] parses the script once, every later [call] only invokes a function.
/// Calls for one plugin are serialized because they all go through this single
/// isolate's mailbox. A timeout or a crash must be followed by a restart.
class PluginRuntime {
  PluginRuntime._(this.pluginId, this._isolate, this._inbox, this._errors);

  /// How much guest memory one plugin may hold.
  ///
  /// wasd grows a linear memory on the guest's own demand and offers the host
  /// no limit, so this is a watchdog rather than a fence: the size is read at
  /// every dispatch boundary and a runtime past the cap is thrown away instead
  /// of being allowed to keep growing. A single call that allocates its way
  /// past the host's own memory can still fail inside that call — what this
  /// buys is that a plugin leaking across calls stops at the next one, with a
  /// message naming it and the size.
  static const int maxGuestMemoryBytes = 64 * 1024 * 1024;

  final String pluginId;
  final Isolate _isolate;
  final RawReceivePort _inbox;
  final RawReceivePort _errors;

  final _pending = <int, Completer<Map<String, Object?>>>{};
  late final SendPort _commands;
  late final SendPort _hostReplies;
  int _nextRequest = 1;
  bool _closed = false;

  /// How long one dispatch may take before the caller is told it timed out.
  ///
  /// Overridable because a test host interpreting the same kernel is far
  /// slower than a release build: the product default is 20 s, the suite asks
  /// for minutes rather than reacting to machine load.
  Duration timeout = const Duration(seconds: 60);

  static Future<PluginRuntime> start({
    Duration timeout = const Duration(seconds: 60),
    required Uint8List kernel,
    required String pluginId,
    required PluginHostCall hostCall,
  }) async {
    final inbox = RawReceivePort();
    final errors = RawReceivePort();
    final ready = Completer<(SendPort, SendPort)>();

    final runtime = PluginRuntime._(
      pluginId,
      await Isolate.spawn(
        _runtimeMain,
        <Object?>[
          inbox.sendPort,
          TransferableTypedData.fromList(<Uint8List>[kernel]),
          pluginId,
        ],
        onError: errors.sendPort,
        onExit: errors.sendPort,
        debugName: 'plugin:$pluginId',
      ),
      inbox,
      errors,
    )..timeout = timeout;

    inbox.handler = (Object? message) {
      if (message is Map && message['type'] == 'ready') {
        if (!ready.isCompleted) {
          ready.complete((
            message['commands'] as SendPort,
            message['hostReplies'] as SendPort,
          ));
        }
        return;
      }
      runtime._onMessage(message, hostCall);
    };
    errors.handler = (Object? message) {
      if (message is List && message.isNotEmpty) {
        runtime._failAll(
          PluginRuntimeException('plugin $pluginId crashed: ${message.first}'),
        );
      } else if (message is String) {
        runtime._failAll(
          PluginRuntimeException('plugin $pluginId exited: $message'),
        );
      }
    };

    final (commands, hostReplies) = await ready.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () =>
          throw PluginRuntimeException('plugin $pluginId did not start'),
    );
    runtime._commands = commands;
    runtime._hostReplies = hostReplies;
    return runtime;
  }

  void _onMessage(Object? message, PluginHostCall hostCall) {
    if (message is! Map) return;
    final type = message['type'];
    if (type == 'reply') {
      final id = message['id'] as int?;
      final completer = id == null ? null : _pending.remove(id);
      if (completer == null) return;
      if (message['ok'] == true) {
        completer.complete((message['result'] as Map).cast<String, Object?>());
      } else {
        completer.completeError(
          PluginRuntimeException('${message['error'] ?? 'plugin failed'}'),
        );
      }
      return;
    }
    if (type == 'host') {
      final id = message['id'] as int;
      final kind = message['kind'] as String;
      final payload =
          (message['payload'] as Map?)?.cast<String, dynamic>() ??
          <String, dynamic>{};
      unawaited(() async {
        Map<String, Object?> value;
        try {
          value = await hostCall(kind, payload);
        } catch (error) {
          value = <String, Object?>{'ok': false, 'error': '$error'};
        }
        _hostReplies.send(<String, Object?>{'id': id, 'value': value});
      }());
    }
  }

  void _failAll(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
  }

  Future<Map<String, Object?>> _send(Map<String, Object?> command) {
    if (_closed) {
      throw PluginRuntimeException('plugin $pluginId is closed');
    }
    final id = _nextRequest++;
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;
    _commands.send(<String, Object?>{...command, 'id': id});
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw PluginRuntimeException(
          'plugin $pluginId timed out after ${timeout.inSeconds}s',
        );
      },
    );
  }

  /// Parses `script` (prelude + main.lua) once, into the long-lived state.
  ///
  /// Throws when the script does not load: a failed load must not be silent,
  /// or the next call would blame the wrong thing.
  Future<void> load(
    String script, {
    Map<String, Object?> config = const <String, Object?>{},
  }) async {
    final result = await _send(<String, Object?>{
      'kind': 'load',
      'script': script,
      'config': config,
    });
    if (result['ok'] != true) {
      throw PluginRuntimeException('${result['error'] ?? 'load failed'}');
    }
  }

  /// Runs one op: `panel_state`, `call_tool`, `on_tick`, …
  Future<Map<String, Object?>> call(
    String op, {
    Map<String, Object?> args = const <String, Object?>{},
    Map<String, Object?> config = const <String, Object?>{},
  }) {
    return _send(<String, Object?>{
      'kind': 'call',
      'op': op,
      'args': args,
      'config': config,
    });
  }

  /// Kills the isolate. In-flight calls fail; a later call needs a new runtime.
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    _failAll(PluginRuntimeException('plugin $pluginId was disposed'));
    _inbox.close();
    _errors.close();
    _isolate.kill(priority: Isolate.immediate);
  }
}

/// The message a runtime past [PluginRuntime._maxGuestMemoryBytes] gets, or
/// null when it is still inside the cap.
///
/// A pure function so the rule can be tested without allocating 64 MiB in a
/// guest: growing a Lua string that far takes minutes in wasd, which is a test
/// nobody would keep.
@visibleForTesting
String? guestMemoryBreach(int bytes, String pluginId) {
  if (bytes <= PluginRuntime.maxGuestMemoryBytes) return null;
  return 'plugin memory_limit: $pluginId holds ${bytes ~/ (1024 * 1024)} MiB, '
      'past the ${PluginRuntime.maxGuestMemoryBytes ~/ (1024 * 1024)} MiB a '
      'plugin may hold';
}

/// What a pooled runtime must be able to do when it is dropped.
/// The pool does not care what else a runtime is.
abstract interface class DisposableRuntime {
  Future<void> dispose();
}

class PluginRuntimeException implements Exception {
  PluginRuntimeException(this.message);

  final String message;

  @override
  String toString() => 'PluginRuntimeException: $message';
}

// ---------------------------------------------------------------------------
// isolate side
// ---------------------------------------------------------------------------

/// Message envelope for one command inside the isolate.
class _Command {
  _Command(this.kind, this.op, this.script, this.args, this.config);

  factory _Command.from(Object? raw) {
    final map = (raw as Map).cast<String, Object?>();
    return _Command(
      map['kind'] as String,
      map['op'] as String?,
      map['script'] as String?,
      (map['args'] as Map?)?.cast<String, Object?>() ??
          const <String, Object?>{},
      (map['config'] as Map?)?.cast<String, Object?>() ??
          const <String, Object?>{},
    );
  }

  final String kind;
  final String? op;
  final String? script;
  final Map<String, Object?> args;
  final Map<String, Object?> config;
}

Future<void> _runtimeMain(List<Object?> args) async {
  final mainPort = args[0] as SendPort;
  final kernel = (args[1] as TransferableTypedData).materialize().asUint8List();
  final pluginId = args[2] as String;

  final inbox = RawReceivePort();
  final hostReplies = RawReceivePort();
  final hostPending = <int, Completer<Map<String, Object?>>>{};
  var nextHostId = 1;

  hostReplies.handler = (Object? raw) {
    final map = (raw as Map).cast<String, Object?>();
    final id = map['id'] as int;
    hostPending
        .remove(id)
        ?.complete((map['value'] as Map).cast<String, Object?>());
  };

  Future<Map<String, Object?>> hostCall(
    String kind,
    Map<String, dynamic> payload,
  ) {
    final id = nextHostId++;
    final completer = Completer<Map<String, Object?>>();
    hostPending[id] = completer;
    mainPort.send(<String, Object?>{
      'type': 'host',
      'id': id,
      'kind': kind,
      'payload': payload,
    });
    return completer.future;
  }

  final _WasmKernel wasm;
  try {
    wasm = await _WasmKernel.compile(kernel, pluginId, hostCall);
  } catch (error) {
    mainPort.send(<String, Object?>{
      'type': 'ready',
      'commands': inbox.sendPort,
      'hostReplies': hostReplies.sendPort,
    });
    inbox.handler = (Object? raw) {
      final replyId = (raw as Map)['id'];
      mainPort.send(<String, Object?>{
        'type': 'reply',
        'id': replyId,
        'ok': false,
        'error': 'kernel failed to load: $error',
      });
    };
    return;
  }

  mainPort.send(<String, Object?>{
    'type': 'ready',
    'commands': inbox.sendPort,
    'hostReplies': hostReplies.sendPort,
  });

  inbox.handler = (Object? raw) async {
    final id = (raw as Map)['id'];
    final command = _Command.from(raw);
    try {
      final result = await wasm.run(command);
      mainPort.send(<String, Object?>{
        'type': 'reply',
        'id': id,
        'ok': true,
        'result': result,
      });
    } catch (error) {
      mainPort.send(<String, Object?>{
        'type': 'reply',
        'id': id,
        'ok': false,
        'error': '$error',
      });
    }
  };
}

/// Drives `lua.wasm` through the ABI in `bridge.c`.
class _WasmKernel {
  _WasmKernel(this._memory, this._exports, this._pluginId);

  final Memory _memory;
  final Map<String, Object?> _exports;
  final String _pluginId;

  static Future<_WasmKernel> compile(
    Uint8List bytes,
    String pluginId,
    Future<Map<String, Object?>> Function(String, Map<String, dynamic>)
    hostCall,
  ) async {
    Module module;
    try {
      module = Module(
        Uint8List.fromList(bytes).buffer,
        features: const {CoreFeature.exceptionHandling},
      );
    } catch (_) {
      module = Module(Uint8List.fromList(bytes).buffer);
    }

    late final _WasmKernel kernel;
    final imports = <String, ModuleImports>{};
    for (final descriptor in Module.imports(module)) {
      if (descriptor.kind != ImportExportKind.function) {
        throw StateError(
          'lua.wasm has a non-function import '
          '${descriptor.module}.${descriptor.name}',
        );
      }
      imports.putIfAbsent(descriptor.module, () => {})[descriptor
          .name] = ImportExportKind.function((List<Object?> args) async {
        if (descriptor.module == 'cuplivo' && descriptor.name == 'host_call') {
          return _answerHostCall(args, hostCall, kernel);
        }
        // The remaining imports are WASI stubs the guest never reaches.
        return 0;
      });
    }

    final instance = await WebAssembly.instantiateModule(module, imports);
    final memoryExport = instance.exports['memory'];
    if (memoryExport is! MemoryImportExportValue) {
      throw StateError('lua.wasm exports no memory');
    }
    kernel = _WasmKernel(
      memoryExport.ref,
      Map<String, Object?>.from(instance.exports),
      pluginId,
    );
    await kernel.invoke('_initialize', const <Object?>[]);
    return kernel;
  }

  Uint8List get _view => _memory.buffer.asUint8List();

  String readString(int ptr, int length) {
    final end = (ptr + length).clamp(0, _view.length);
    final start = ptr.clamp(0, end);
    return utf8.decode(_view.sublist(start, end), allowMalformed: true);
  }

  void writeBytes(int ptr, Uint8List bytes) {
    final end = ptr + bytes.length;
    if (end > _view.length) {
      throw PluginRuntimeException('host answer does not fit guest memory');
    }
    _view.setRange(ptr, end, bytes);
  }

  /// How much guest memory one plugin may hold.
  ///
  /// wasd grows a linear memory on the guest's own demand and offers no limit
  /// to the host, so this is a watchdog rather than a fence: the size is read
  /// at every dispatch boundary, and a runtime past the cap is thrown away
  /// instead of being allowed to keep growing. A single call that allocates
  /// its way past the host's own memory can still fail inside that call — what
  /// this buys is that a plugin leaking across calls is stopped at the next
  /// one, with a message that says which plugin and how much.
  Future<Object?> invoke(String name, List<Object?> args) async {
    final export = _exports[name];
    if (export is! FunctionImportExportValue) {
      throw StateError('lua.wasm has no export $name');
    }
    final value = export.ref(args);
    final result = value is Future ? await value : value;
    final breach = guestMemoryBreach(_memory.buffer.lengthInBytes, _pluginId);
    if (breach != null) throw PluginRuntimeException(breach);
    return result;
  }

  /// One request: JSON in, JSON out.
  Future<Map<String, Object?>> run(_Command command) async {
    final request = <String, Object?>{
      'op': command.kind == 'load' ? 'load' : command.op,
      if (command.script != null) 'script': command.script,
      'config': command.config,
      'plugin_id': _pluginId,
      'args': command.args,
    };
    final bytes = utf8.encode(jsonEncode(request));
    final ptr = (await invoke('cuplivo_alloc', <Object?>[bytes.length])) as int;
    writeBytes(ptr, bytes);
    final response = await invoke('cuplivo_dispatch', <Object?>[
      ptr,
      bytes.length,
    ]);
    if (response is! int) {
      throw PluginRuntimeException('dispatch returned $response');
    }
    final length = (await invoke('cuplivo_resp_len', const <Object?>[])) as int;
    final text = readString(response, length);
    await invoke('cuplivo_free', <Object?>[ptr]);
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw PluginRuntimeException('kernel answered a non-object');
    }
    return decoded.cast<String, Object?>();
  }
}

/// The `cuplivo.host_call` import: read the guest request, answer into it.
Future<int> _answerHostCall(
  List<Object?> args,
  Future<Map<String, Object?>> Function(String, Map<String, dynamic>) hostCall,
  _WasmKernel kernel,
) async {
  final requestPtr = args[0] as int;
  final requestLength = args[1] as int;
  final responsePtr = args[2] as int;
  final responseCapacity = args[3] as int;

  final decoded = jsonDecode(kernel.readString(requestPtr, requestLength));
  final map = decoded is Map
      ? decoded.cast<String, dynamic>()
      : <String, dynamic>{};
  final kind = map['kind']?.toString() ?? '';
  final payload =
      (map['payload'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};

  final answer = await hostCall(kind, payload);
  final bytes = utf8.encode(jsonEncode(answer));
  if (bytes.length > responseCapacity) return -2;
  kernel.writeBytes(responsePtr, bytes);
  return bytes.length;
}
