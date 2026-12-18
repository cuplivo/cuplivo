import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_sandbox.dart';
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
      host!.viewForInstance(PluginRuntimeKey.plugin('cpl-stalled')),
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

  test('the nine colours come from the app theme, not from the page', () {
    final light = pluginThemeTokens(ThemeData.light());
    final dark = pluginThemeTokens(ThemeData.dark());

    // The same names the sandbox injects: one list, so a tenth value cannot be
    // added in one place and forgotten in the other.
    expect(light.keys, PluginSandbox.themeVariables);
    expect(dark.keys, PluginSandbox.themeVariables);
    for (final entry in light.entries) {
      if (entry.key == '--cpl-text-scale') {
        expect(entry.value, '1.000');
        continue;
      }
      expect(
        RegExp(r'^#[0-9a-f]{6}$').hasMatch(entry.value),
        isTrue,
        reason: '${entry.key}: ${entry.value}',
      );
    }
    expect(
      pluginThemeTokens(ThemeData.light(), textScale: 1.25)['--cpl-text-scale'],
      '1.250',
    );
    // A light app and a dark app must not produce the same background.
    expect(light['--cpl-bg'], isNot(dark['--cpl-bg']));
  });
}
