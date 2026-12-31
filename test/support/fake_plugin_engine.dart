import 'dart:async';

import 'package:Cuplivo/core/services/plugins/plugin_page_engine.dart';
import 'package:flutter/widgets.dart';

/// A plugin page with no platform view: the tests answer the render script
/// themselves and can see every script the host evaluates.
///
/// It extends the real engine because [PluginPageEngines] hands tests a
/// `PluginPageEngine`; the parts a fake needs are the two bridge methods plus
/// an [evaluate] that posts the page's answer back over [handler].
final class FakePluginEngine extends PluginPageEngine {
  FakePluginEngine({required super.key});

  Future<Object?> Function(Object? message)? handler;
  final List<String> scripts = <String>[];
  int loads = 0;
  bool sawEvent = false;
  bool _disposed = false;
  bool _stallRender = false;
  Completer<void>? _renderStall;

  /// The GenUI source the page returns for a render script.
  String Function(String script)? renderSource;

  /// Holds the next render request open until [releaseRender], like a stalled
  /// WebView platform call.
  void stallNextRender() {
    _stallRender = true;
    _renderStall = Completer<void>();
  }

  void releaseRender() {
    _stallRender = false;
    final stall = _renderStall;
    _renderStall = null;
    if (stall != null && !stall.isCompleted) stall.complete();
  }

  @override
  void handleCalls(Future<Object?> Function(Object? message) callback) {
    handler = callback;
  }

  @override
  Future<void> get ready => Future<void>.value();

  @override
  Future<void> get viewReady => Future<void>.value();

  @override
  bool get isDisposed => _disposed;

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {
    loads++;
  }

  @override
  Widget buildView() => const SizedBox.shrink();

  @override
  Future<void> setVisible(bool visible) async {}

  @override
  Future<void> evaluate(String script) async {
    scripts.add(script);
    if (script.contains('__cuplivo.emitBatch')) {
      sawEvent = true;
      return;
    }
    final match = RegExp(r'__cuplivo\.render\((\d+)').firstMatch(script);
    if (match == null) return;
    if (_stallRender) {
      await (_renderStall ??= Completer<void>()).future;
    }
    final source = renderSource?.call(script) ?? 'root = Text(text="ok")';
    unawaited(
      handler!(<String, Object?>{
        'kind': 'rendered',
        'id': int.parse(match.group(1)!),
        'message': <String, Object?>{'ok': true, 'source': source},
      }),
    );
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
  }
}
