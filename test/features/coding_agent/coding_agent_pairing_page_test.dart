import 'dart:convert';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/models/coding_agent_host.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/coding_agent_host_provider.dart';
import 'package:Cuplivo/core/services/coding_agent/connection_factory.dart';
import 'package:Cuplivo/core/services/coding_agent/host_secrets_store.dart';
import 'package:Cuplivo/core/services/coding_agent/local_daemon_detector.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/server_info.dart';
import 'package:Cuplivo/features/coding_agent/pages/coding_agent_pairing_page.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/snackbar.dart';

import '../../support/business_test_harness.dart';

String _offerUrl(Map<String, Object?> offer) =>
    'https://app.paseo.sh/#offer=${base64UrlEncode(utf8.encode(jsonEncode(offer)))}';

const _offer = <String, Object?>{
  'v': 2,
  'serverId': 'srv-1',
  'daemonPublicKeyB64': 'AAAA',
  'relay': <String, Object?>{
    'endpoint': 'relay.example.com:443',
    'useTls': true,
  },
};

const _detected = LocalCodingAgentDaemon(
  listen: '127.0.0.1:6767',
  paseoHome: '/home/user/.paseo',
  pid: 4242,
  localCredential: 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq',
);

/// A loaded-assistant view without the Drift-backed store, keeping the same
/// contract the pairing page relies on (rows, getById, update, notify).
final class _InMemoryAssistantProvider extends AssistantProvider {
  _InMemoryAssistantProvider({required super.preferences});

  final List<Assistant> _rows = <Assistant>[];

  @override
  List<Assistant> get assistants => List<Assistant>.unmodifiable(_rows);

  @override
  List<Assistant> get chatAssistants => List<Assistant>.unmodifiable(
    _rows.where((assistant) => !assistant.isRemoteAgentHost),
  );

  /// Seeds a row directly: the in-memory provider owns its list, so
  /// [AssistantProvider.addCodingAgentHostAssistant] (which appends to the
  /// parent's list and persists) would leave [getById] blind.
  void seedRow(Assistant assistant) {
    _rows.add(assistant);
    notifyListeners();
  }

  @override
  Assistant? getById(String id) {
    for (final row in _rows) {
      if (row.id == id) return row;
    }
    return null;
  }

  @override
  Future<void> updateAssistant(Assistant updated) async {
    final index = _rows.indexWhere((row) => row.id == updated.id);
    if (index == -1) return;
    _rows[index] = updated;
    notifyListeners();
  }

  @override
  Future<bool> deleteAssistant(String id) async {
    final index = _rows.indexWhere((row) => row.id == id);
    if (index == -1) return false;
    _rows.removeAt(index);
    notifyListeners();
    return true;
  }
}

/// Proves hosts on demand: each [proveAndStore] records the candidate, then
/// reports the scripted verdict with the matching phase.
final class _StubHostConnections extends CodingAgentHostProvider {
  _StubHostConnections({required super.assistants, required super.secrets});

  CodingAgentConnectionProbe result = CodingAgentConnectionProbe.succeeded(
    const PaseoServerInfo(serverId: 'srv-1', version: '0.20.2'),
  );
  final List<CodingAgentHost> proved = <CodingAgentHost>[];
  final List<String?> provedPasswords = <String?>[];
  final List<String> resets = <String>[];
  final List<String> probedNow = <String>[];
  final Map<String, HostPhase> _phases = <String, HostPhase>{};
  final Map<String, CodingAgentConnectionFailure?> _failures =
      <String, CodingAgentConnectionFailure?>{};

  @override
  HostPhase phaseOf(String assistantId) =>
      _phases[assistantId] ?? HostPhase.unknown;

  @override
  CodingAgentConnectionFailure? failureOf(String assistantId) =>
      _failures[assistantId];

  @override
  Future<void> probeNow(String assistantId) async {
    probedNow.add(assistantId);
  }

  @override
  Future<CodingAgentConnectionProbe> proveAndStore(
    Assistant assistant,
    CodingAgentHost candidate, {
    String? password,
  }) async {
    proved.add(candidate);
    provedPasswords.add(password);
    if (result.success) {
      _phases[assistant.id] = HostPhase.connected;
      _failures[assistant.id] = null;
    } else {
      _phases[assistant.id] = switch (result.failure) {
        CodingAgentConnectionFailure.needsPassword ||
        CodingAgentConnectionFailure.incorrectPassword => HostPhase.needsAuth,
        CodingAgentConnectionFailure.needsUpgrade ||
        CodingAgentConnectionFailure.incompatibleProtocol =>
          HostPhase.needsUpgrade,
        _ => HostPhase.failed,
      };
      _failures[assistant.id] = result.failure;
    }
    notifyListeners();
    return result;
  }

  @override
  void reset(String assistantId) {
    resets.add(assistantId);
    final had = _phases.remove(assistantId) != null;
    _failures.remove(assistantId);
    if (had) notifyListeners();
  }

  @override
  void ensureChecked(Iterable<Assistant> assistants) {}
}

final class _FakeSecretsStore implements CodingAgentHostSecretsStore {
  final Map<String, String> passwords = <String, String>{};

  @override
  Future<String?> passwordFor(String assistantId) async =>
      passwords[assistantId];

  @override
  Future<void> storePassword(String assistantId, String password) async {
    passwords[assistantId] = password;
  }

  @override
  Future<void> forget(String assistantId) async {
    passwords.remove(assistantId);
  }
}

final class _FakeDetector extends LocalCodingAgentDaemonDetector {
  _FakeDetector(this.result);

  final LocalCodingAgentDaemon? result;
  int calls = 0;

  @override
  Future<LocalCodingAgentDaemon?> detect({
    String? paseoHome,
    String? homeDirectory,
    Map<String, String>? environment,
  }) async {
    calls += 1;
    return result;
  }
}

/// Reads the text in the field registered under [key]. The pairing page
/// wraps each field in its private `_FilledTextField`, so the inner
/// `TextField` does not carry the key; the `EditableText` below it does
/// via the same controller.
String _textInField(WidgetTester tester, Key key) {
  final editable = tester.widget<EditableText>(
    find.descendant(of: find.byKey(key), matching: find.byType(EditableText)),
  );
  return editable.controller.text;
}

bool _isObscured(WidgetTester tester, Key key) {
  final editable = tester.widget<EditableText>(
    find.descendant(of: find.byKey(key), matching: find.byType(EditableText)),
  );
  return editable.obscureText;
}

Future<
  ({
    _InMemoryAssistantProvider assistants,
    _StubHostConnections connections,
    String id,
  })
>
_seedShell(WidgetTester tester) async {
  late _InMemoryAssistantProvider assistants;
  late _StubHostConnections connections;
  late String id;
  await tester.runAsync(() async {
    assistants = _InMemoryAssistantProvider(
      preferences: createBusinessTestPreferences(),
    );
    await assistants.loaded;
    id = 'host-new';
    assistants.seedRow(
      Assistant.codingAgentHostAssistant(id: id, name: 'New daemon'),
    );
    connections = _StubHostConnections(
      assistants: assistants,
      secrets: _FakeSecretsStore(),
    );
  });
  return (assistants: assistants, connections: connections, id: id);
}

Future<AppLocalizations> _pumpPage(
  WidgetTester tester, {
  required _InMemoryAssistantProvider assistants,
  required _StubHostConnections connections,
  required String assistantId,
  Future<String?> Function(BuildContext context)? scanQrCode,
  _FakeDetector? detector,
}) async {
  tester.view.physicalSize = const Size(420, 1100);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AssistantProvider>.value(value: assistants),
        ChangeNotifierProvider<CodingAgentHostProvider>.value(
          value: connections,
        ),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => AppSnackBarOverlay(child: child!),
        home: CodingAgentPairingPage(
          assistantId: assistantId,
          scanQrCode: scanQrCode,
          localDetector: detector ?? _FakeDetector(null),
          localDetectionEnabled: false,
        ),
      ),
    ),
  );
  // First pump runs the open-time seed; the second paints initial state.
  await tester.pump();
  await tester.pump();
  return AppLocalizations.of(
    tester.element(find.byType(CodingAgentPairingPage)),
  )!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'an unpaired shell shows the link method and no password seeding',
    (tester) async {
      final seeded = await _seedShell(tester);
      final l10n = await _pumpPage(
        tester,
        assistants: seeded.assistants,
        connections: seeded.connections,
        assistantId: seeded.id,
      );

      expect(find.byKey(const Key('coding-agent-method-link')), findsOneWidget);
      expect(
        find.byKey(const Key('coding-agent-method-direct')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('coding-agent-method-tailcat')),
        findsOneWidget,
      );
      expect(l10n.codingAgentHostMethodLink, isNotEmpty);

      // The link method is default; the name is seeded, credentials are not.
      expect(find.byKey(const Key('coding-agent-link-field')), findsOneWidget);
      final fields = tester
          .widgetList<TextField>(find.byType(TextField))
          .toList();
      expect(fields.first.controller!.text, 'New daemon');
      expect(
        fields.where((field) => field.controller!.text.isEmpty),
        hasLength(greaterThanOrEqualTo(2)),
      );
      expect(
        find.byKey(const Key('coding-agent-password-field')),
        findsOneWidget,
      );
      expect(
        _isObscured(tester, const Key('coding-agent-password-field')),
        isTrue,
      );
      expect(
        _textInField(tester, const Key('coding-agent-password-field')),
        isEmpty,
      );
      // Nothing to re-prove on open for an unpaired shell.
      expect(seeded.connections.probedNow, isEmpty);
    },
  );

  testWidgets('a failed proof keeps the typed text and shows the error', (
    tester,
  ) async {
    final seeded = await _seedShell(tester);
    seeded.connections.result = CodingAgentConnectionProbe.failed(
      CodingAgentConnectionFailure.incorrectPassword,
    );
    final l10n = await _pumpPage(
      tester,
      assistants: seeded.assistants,
      connections: seeded.connections,
      assistantId: seeded.id,
    );

    await tester.enterText(
      find.byKey(const Key('coding-agent-link-field')),
      _offerUrl(_offer),
    );
    await tester.pump();
    await tester.enterText(
      find.byKey(const Key('coding-agent-password-field')),
      's3cret',
    );
    await tester.pump();

    await tester.tap(find.byKey(const Key('coding-agent-confirm')));
    await tester.pumpAndSettle();

    expect(seeded.connections.proved, hasLength(1));
    expect(seeded.connections.proved.single.serverId, 'srv-1');
    expect(seeded.connections.provedPasswords, <String?>['s3cret']);
    expect(find.text(l10n.codingAgentHostIncorrectPassword), findsOneWidget);
    // Drain the snackbar fully — auto-dismiss timer plus its exit
    // animation — so no timer or ticker leaks past the test boundary.
    // Poll in small steps: a single large jump lands mid-animation.
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 250));
      if (find.text(l10n.codingAgentHostIncorrectPassword).evaluate().isEmpty) {
        break;
      }
    }

    // Prove-before-save: nothing was cleared, nothing became paired.
    expect(
      _textInField(tester, const Key('coding-agent-link-field')),
      _offerUrl(_offer),
    );
    expect(
      _textInField(tester, const Key('coding-agent-password-field')),
      's3cret',
    );
    expect(seeded.assistants.getById(seeded.id)!.codingAgentHost, isNull);
  });

  testWidgets('a successful proof clears the credential fields', (
    tester,
  ) async {
    final seeded = await _seedShell(tester);
    await _pumpPage(
      tester,
      assistants: seeded.assistants,
      connections: seeded.connections,
      assistantId: seeded.id,
    );

    await tester.enterText(
      find.byKey(const Key('coding-agent-link-field')),
      _offerUrl(_offer),
    );
    await tester.pump();
    await tester.enterText(
      find.byKey(const Key('coding-agent-password-field')),
      's3cret',
    );
    await tester.pump();

    await tester.tap(find.byKey(const Key('coding-agent-confirm')));
    await tester.pumpAndSettle();

    expect(seeded.connections.proved, hasLength(1));
    expect(_textInField(tester, const Key('coding-agent-link-field')), isEmpty);
    expect(
      _textInField(tester, const Key('coding-agent-password-field')),
      isEmpty,
    );
    expect(seeded.connections.phaseOf(seeded.id), HostPhase.connected);
    expect(find.text('s3cret'), findsNothing);
    // Let any transient UI (the snackbar layer) fully settle before the
    // tree is torn down.
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 250));
      if (tester.binding.hasScheduledFrame == false &&
          tester.binding.transientCallbackCount == 0) {
        break;
      }
    }
  });

  testWidgets('switching to the direct method swaps the field', (tester) async {
    final seeded = await _seedShell(tester);
    await _pumpPage(
      tester,
      assistants: seeded.assistants,
      connections: seeded.connections,
      assistantId: seeded.id,
    );

    await tester.tap(find.byKey(const Key('coding-agent-method-direct')));
    await tester.pump();

    expect(find.byKey(const Key('coding-agent-direct-field')), findsOneWidget);
    expect(find.byKey(const Key('coding-agent-link-field')), findsNothing);
  });

  testWidgets('the local method runs detection and offers the found daemon', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final seeded = await _seedShell(tester);
    final detector = _FakeDetector(_detected);
    // Re-pump with the local method offered (desktop seam).
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AssistantProvider>.value(
            value: seeded.assistants,
          ),
          ChangeNotifierProvider<CodingAgentHostProvider>.value(
            value: seeded.connections,
          ),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => AppSnackBarOverlay(child: child!),
          home: CodingAgentPairingPage(
            assistantId: seeded.id,
            localDetector: detector,
            localDetectionEnabled: true,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('coding-agent-method-local')), findsOneWidget);
    await tester.tap(find.byKey(const Key('coding-agent-method-local')));
    await tester.pump();
    await tester.pump();

    expect(detector.calls, greaterThanOrEqualTo(1));
    expect(find.textContaining(_detected.listen), findsWidgets);
    expect(find.byKey(const Key('coding-agent-detect-local')), findsOneWidget);
    // The token is never rendered into the tree.
    expect(find.textContaining(_detected.localCredential), findsNothing);
    // Restore inline (not addTearDown): the binding verifies foundation
    // debug variables unset before test-body tear-downs run.
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('the scan affordance is mobile-only but never seeded', (
    tester,
  ) async {
    final seeded = await _seedShell(tester);
    await _pumpPage(
      tester,
      assistants: seeded.assistants,
      connections: seeded.connections,
      assistantId: seeded.id,
      scanQrCode: (_) async => _offerUrl(_offer),
    );

    // The page offers the scan button when the platform gate passes (this
    // runner reports a mobile-capable target); the seeded scan callback is
    // the same prove path a paste takes. Pin its presence and that the
    // link field still starts empty.
    expect(find.byKey(const Key('coding-agent-scan')), findsOneWidget);
    expect(_textInField(tester, const Key('coding-agent-link-field')), isEmpty);
  });
}
