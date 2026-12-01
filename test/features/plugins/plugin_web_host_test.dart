import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_web_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// A page that never comes up is the failure mode this host must not have: no
/// engine in a widget test, a platform view that stalls on a real one, a browser
/// that is killed mid-mount. Every one of them would otherwise leave a slot
/// waiting for a callback that never arrives.
void main() {
  testWidgets('a page that never starts fails instead of waiting forever', (
    tester,
  ) async {
    PluginWebHostState? host;
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWebHost(
          mountTimeout: const Duration(milliseconds: 50),
          buildHost: (state) => host = state,
          child: const SizedBox.shrink(),
        ),
      ),
    );
    expect(host, isNotNull);

    // No platform in a widget test, so `onWebViewCreated` never fires — exactly
    // the shape of a stalled engine.
    // The expectation is attached *before* the clock moves: a future that
    // rejects with nobody listening is an unhandled error, not a passing test.
    final pending = expectLater(
      host!.viewFor('cpl-stalled'),
      throwsA(
        isA<PluginHostException>().having(
          (error) => error.toString(),
          'detail',
          contains('did not start'),
        ),
      ),
    );

    // The timeout is a real timer, so it needs the clock to move.
    await tester.pump(const Duration(milliseconds: 60));
    await pending;

    // The dead page is dropped, so the next render mounts a fresh one rather
    // than reusing the corpse.
    expect(host!.mountedIds, isNot(contains('cpl-stalled')));
  });

}
