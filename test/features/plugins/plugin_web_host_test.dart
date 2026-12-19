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
          // A widget test has no `InAppWebViewPlatform`, so the platform
          // predicate is false on Linux and true on Windows — which made this
          // case reach the engine refusal on CI and the timeout here. The host
          // takes the predicate as an override for exactly this reason: declare
          // that a page *can* mount, and let no platform answer.
          mountable: true,
          mountTimeout: const Duration(milliseconds: 50),
          buildHost: (state) => host = state,
          child: const SizedBox.shrink(),
        ),
      ),
    );
    expect(host, isNotNull);

    // Nothing ever answers `onWebViewCreated` — exactly the shape of a stalled
    // engine.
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

  testWidgets('without an engine the host refuses at once, never hangs', (
    tester,
  ) async {
    PluginWebHostState? host;
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWebHost(
          mountable: false,
          buildHost: (state) => host = state,
          child: const SizedBox.shrink(),
        ),
      ),
    );
    expect(host, isNotNull);

    // The other half of the pair: a build that cannot mount says so in the
    // caller's own words instead of arming a mount timer that nothing answers.
    // No clock moves here — the future settles on its own.
    await expectLater(
      host!.viewForInstance(PluginRuntimeKey.plugin('cpl-no-engine')),
      throwsA(
        isA<PluginHostException>().having(
          (error) => error.toString(),
          'detail',
          contains('no plugin engine'),
        ),
      ),
    );
    expect(host!.mountedIds, isEmpty);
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

  group('a panel claim belongs to a page that exists', () {
    late List<(PluginRuntimeKey, bool)> claims;
    setUp(() {
      claims = <(PluginRuntimeKey, bool)>[];
      PluginWebHostState.onInstancePanelChanged = (key, open) =>
          claims.add((key, open));
    });
    tearDown(() => PluginWebHostState.onInstancePanelChanged = null);

    // Two shapes of the same defect. A claim — the host's `_panelKey` and
    // `_panelFrame` — is what tells the host *where* to paint a page it also
    // holds in `_mounted`. Without a page those two numbers paint nothing the
    // user can see for a full-window claim, and paint the *last* measured
    // rectangle for a framed one, over whatever screen replaced the page.
    testWidgets('unmounting the claimed instance drops the claim', (
      tester,
    ) async {
      PluginWebHostState? host;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWebHost(
            // No engine: the claim is state, not a platform view.
            mountable: false,
            buildHost: (state) => host = state,
            child: const SizedBox.shrink(),
          ),
        ),
      );
      final key = PluginRuntimeKey(pluginId: 'cpl-ghost', instanceId: 'conv:a');

      await host!.openPanelInstance(key);
      host!.setPanelFrame(const Rect.fromLTWH(0, 0, 320, 480));
      await tester.pump();
      expect(host!.panelOpen, isTrue);
      expect(host!.panelFrame, isNotNull);

      host!.unmountInstance(key);
      await tester.pump();

      expect(host!.panelOpen, isFalse);
      expect(host!.panelFrame, isNull);
      expect(claims, [(key, true), (key, false)]);
    });

    testWidgets('a page that times out while claimed leaves no claim', (
      tester,
    ) async {
      PluginWebHostState? host;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWebHost(
            mountable: true,
            mountTimeout: const Duration(milliseconds: 50),
            buildHost: (state) => host = state,
            child: const SizedBox.shrink(),
          ),
        ),
      );
      final key = PluginRuntimeKey(pluginId: 'cpl-ghost', instanceId: 'conv:a');

      // Nobody ever answers `onWebViewCreated`: the shape of the mount timeout
      // that drops the page, and of the provider's own `stop` (both call the
      // same `unmountInstance`).
      final pending = expectLater(
        host!.viewForInstance(key),
        throwsA(isA<PluginHostException>()),
      );
      await host!.openPanelInstance(key);
      host!.setPanelFrame(const Rect.fromLTWH(0, 0, 320, 480));
      await tester.pump(const Duration(milliseconds: 60));
      await pending;
      await tester.pump();

      expect(host!.mountedKeys, isNot(contains(key)));
      expect(host!.panelOpen, isFalse);
      expect(host!.panelFrame, isNull);
      expect(claims, [(key, true), (key, false)]);
    });
  });
}
