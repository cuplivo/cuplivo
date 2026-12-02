import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/assistant.dart';
import '../../../core/models/harness_tailcat_endpoint.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/harness_connection_provider.dart';
import '../../../core/services/haptics.dart';
import '../../../core/services/harness/harness_connection_probe.dart';
import '../../../core/services/harness/harness_tailcat_identity.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_settings_rows.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/ios_text_button.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../../home/controllers/chat_actions.dart';
import '../../home/widgets/assistant_avatar.dart';
import '../../scan/pages/qr_scan_page.dart';
import '../harness_navigation.dart';
import '../widgets/harness_connection_copy.dart';

/// Connection settings for one [AssistantKind.deepSeekHarness] assistant: its
/// name, the way it reaches the remote instance, and that way's credential.
///
/// Two transports exist: the public WebUI launch link printed by `dsh web`, and
/// the ds-hu remote-access plugin's tailcat address. They are not two kinds of
/// assistant — the same harness assistant holds one connection, and the method
/// selector only decides which credential the field below it takes. Whichever
/// is chosen, [HarnessConnectionProvider] proves it before it is saved, so a
/// stored connection is one that worked.
///
/// The page owns no connection state of its own. The provider holds what was
/// last proved, so the dot here and the one on the assistants list are the same
/// answer; the page only re-proves the saved connection when it opens. Neither
/// credential field is ever seeded from storage: a launch token and a tailcat
/// address are both capabilities, and a capability is not something to render
/// on a screen that may be captured.
class HarnessSettingsPage extends StatefulWidget {
  const HarnessSettingsPage({
    super.key,
    required this.assistantId,
    this.scanQrCode,
  });

  final String assistantId;

  /// Test seam for the QR scanner: production leaves it null and pushes the
  /// shared [QrScanPage]; widget tests return a payload without a camera.
  final Future<String?> Function(BuildContext context)? scanQrCode;

  @override
  State<HarnessSettingsPage> createState() => _HarnessSettingsPageState();
}

class _HarnessSettingsPageState extends State<HarnessSettingsPage> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _urlCtrl = TextEditingController();
  final TextEditingController _tailcatCtrl = TextEditingController();

  /// The method the form below the selector is editing. Seeded from the stored
  /// assistant (the method itself is not a secret), and switched locally until
  /// a connection is proved and saved.
  HarnessConnectionMode _mode = HarnessConnectionMode.publicLink;

  /// The identity fields are seeded once: rewriting their text on every
  /// provider notification would move the caret while the user is typing.
  bool _seeded = false;
  bool _confirming = false;
  bool _probeOnOpenScheduled = false;
  bool _autoPopScheduled = false;

  /// This install's tailcat identity: the public half is what the user adds to
  /// the ds-hu plugin's allow-list, the private half is what the tunnel dials
  /// with. Loaded lazily, the first time the tailcat method is on screen.
  HarnessTailcatIdentity? _identity;
  bool _identityRequested = false;
  bool _identityFailed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_seeded) return;
    final assistant = context.read<AssistantProvider>().getById(
      widget.assistantId,
    );
    if (assistant == null) return;
    _seeded = true;
    _nameCtrl.text = assistant.name;
    _mode = assistant.harnessConnectionMode;
    if (_mode == HarnessConnectionMode.tailcat) _ensureIdentityLoaded();
    _scheduleStoredConnectionProbe();
  }

  /// Starts the one-time identity load (or a retry after a failure).
  void _ensureIdentityLoaded({bool retry = false}) {
    if (_identityRequested && !retry) return;
    _identityRequested = true;
    if (retry) setState(() => _identityFailed = false);
    final store = context.read<HarnessTailcatIdentityStore>();
    unawaited(
      store
          .load()
          .then((identity) {
            if (!mounted) return;
            setState(() {
              _identity = identity;
              _identityFailed = false;
            });
          })
          .catchError((Object _) {
            if (!mounted) return;
            setState(() => _identityFailed = true);
          }),
    );
  }

  /// A saved connection is re-proved every time the page opens: a launch token
  /// dies with the remote instance and a tailcat tunnel has to be rebuilt, so a
  /// remembered "connected" would lie.
  void _scheduleStoredConnectionProbe() {
    if (_probeOnOpenScheduled) return;
    _probeOnOpenScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _probeOnOpenScheduled = false;
      if (!mounted) return;
      final assistant = context.read<AssistantProvider>().getById(
        widget.assistantId,
      );
      if (assistant == null || !assistant.hasHarnessConnection) return;
      final connections = context.read<HarnessConnectionProvider>();
      // A list surface may already be proving the same saved link. Do not
      // replace that answer with a second identical probe.
      if (connections.phaseOf(assistant.id) ==
          HarnessConnectionPhase.checking) {
        return;
      }
      unawaited(_probeStoredConnection(connections, assistant));
    });
  }

  Future<void> _probeStoredConnection(
    HarnessConnectionProvider connections,
    Assistant assistant,
  ) async {
    try {
      await connections.check(assistant);
    } catch (_) {
      // A probe that throws is still "not connected": the status card shows
      // the failure, and the next explicit check runs it again. Never an
      // unhandled error.
    }
  }

  void _checkConnection(Assistant assistant) {
    if (context.read<HarnessConnectionProvider>().phaseOf(assistant.id) ==
        HarnessConnectionPhase.checking) {
      return;
    }
    unawaited(
      _probeStoredConnection(
        context.read<HarnessConnectionProvider>(),
        assistant,
      ),
    );
  }

  Future<void> _openWebUi(Assistant assistant) async {
    await openHarnessWebUi(context, assistant.id);
    if (!mounted) return;
    // The WebUI may have healed a cookie or lost the connection while it was
    // open; returning to settings should describe the link it left behind.
    final latest = context.read<AssistantProvider>().getById(assistant.id);
    if (latest == null || !latest.hasHarnessConnection) return;
    await _probeStoredConnection(
      context.read<HarnessConnectionProvider>(),
      latest,
    );
  }

  Future<void> _setAutoOpen(bool value) async {
    // The switch only exists for a configured harness, so this cannot ask the
    // provider for an assistant it would refuse. It replaces any previous
    // choice, which is why the switch is exclusive across assistants.
    await context.read<AssistantProvider>().setHarnessAutoOpen(
      value ? widget.assistantId : null,
    );
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _tailcatCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final assistantProvider = context.watch<AssistantProvider>();
    final assistant = assistantProvider.getById(widget.assistantId);
    if (assistant == null) {
      // Deleted underneath the page (or opened with no assistant): leave on the
      // next frame instead of keeping a dead page on top of the list.
      _scheduleAutoPop();
      return const Scaffold(body: SizedBox.shrink());
    }

    final connections = context.watch<HarnessConnectionProvider>();
    final phase = connections.phaseOf(assistant.id);
    final confirming = _confirming || phase == HarnessConnectionPhase.checking;
    final hasConnection = assistant.hasHarnessConnection;
    // The status card describes the *stored* connection. While the user edits
    // the method or a field, the provider drops the old answer, so the card
    // cannot claim the configuration that is no longer on screen.
    final autoOpen =
        assistantProvider.harnessAutoOpenAssistantId == assistant.id;

    return Scaffold(
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: IosIconButton(
            icon: Lucide.ArrowLeft,
            size: 22,
            minSize: 44,
            semanticLabel: l10n.settingsPageBackButton,
            onTap: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: Text(
          assistant.name.isNotEmpty
              ? assistant.name
              : l10n.assistantHarnessDefaultName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 18, fontWeight: AppFontWeights.semibold),
        ),
        actions: [
          Tooltip(
            message: l10n.assistantSettingsDeleteButton,
            child: IosIconButton(
              icon: Lucide.Trash2,
              size: 21,
              minSize: 44,
              color: cs.onSurface,
              semanticLabel: l10n.assistantSettingsDeleteButton,
              onTap: _confirmDelete,
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                _IdentityCard(
                  assistant: assistant,
                  nameController: _nameCtrl,
                  onNameChanged: _onNameChanged,
                ),
                if (hasConnection) ...[
                  const SizedBox(height: 14),
                  _ConnectionStatusCard(
                    l10n: l10n,
                    phase: phase,
                    failure: connections.failureOf(assistant.id),
                    latency: connections.latencyOf(assistant.id),
                    relayed: connections.relayedOf(assistant.id),
                    relayLabel: connections.relayLabelOf(assistant.id),
                    onOpen: () => unawaited(_openWebUi(assistant)),
                    onCheck: () => _checkConnection(assistant),
                  ),
                ],
                const SizedBox(height: 14),
                _ConnectionCard(
                  l10n: l10n,
                  mode: _mode,
                  onModeChanged: _onModeChanged,
                  urlController: _urlCtrl,
                  tailcatController: _tailcatCtrl,
                  confirming: confirming,
                  onFieldChanged: _onConnectionEdit,
                  onConfirm: _confirmConnection,
                  onScan: _mode == HarnessConnectionMode.tailcat && _canScanQr
                      ? _scanTailcat
                      : null,
                ),
                if (hasConnection) ...[
                  const SizedBox(height: 14),
                  _AutoOpenCard(
                    l10n: l10n,
                    value: autoOpen,
                    onChanged: (value) => unawaited(_setAutoOpen(value)),
                  ),
                ],
                if (_mode == HarnessConnectionMode.tailcat) ...[
                  const SizedBox(height: 14),
                  _TailcatAccessCard(
                    l10n: l10n,
                    identity: _identity,
                    failed: _identityFailed,
                    onRetry: () => _ensureIdentityLoaded(retry: true),
                    onCopy: _copyIdentityKey,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// QR scanning is a camera feature: the platforms the app's scanner widget
  /// covers, and never the web build.
  static bool get _canScanQr =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  Future<void> _scanTailcat() async {
    final scan = widget.scanQrCode;
    final code = scan != null ? await scan(context) : await _pushScanPage();
    if (!mounted || code == null) return;
    final text = code.trim();
    if (text.isEmpty) return;
    // A scan is a paste: fill the field, drop the previous answer, and run the
    // same prove-then-save path the confirm button runs, so an invalid code
    // keeps its text and reports why instead of being stored.
    _tailcatCtrl.text = text;
    _onConnectionEdit();
    await _confirmConnection();
  }

  Future<String?> _pushScanPage() {
    return Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const QrScanPage()));
  }

  Future<void> _copyIdentityKey() async {
    final identity = _identity;
    if (identity == null) return;
    await copyTextWithConfirmation(
      context,
      identity.publicKey,
      message: AppLocalizations.of(context)!.assistantHarnessTailcatKeyCopied,
    );
  }

  void _onNameChanged(String value) {
    final assistantProvider = context.read<AssistantProvider>();
    final assistant = assistantProvider.getById(widget.assistantId);
    if (assistant == null) return;
    unawaited(
      assistantProvider.updateAssistant(assistant.copyWith(name: value)),
    );
  }

  void _onModeChanged(HarnessConnectionMode mode) {
    if (mode == _mode) return;
    Haptics.soft();
    setState(() => _mode = mode);
    if (mode == HarnessConnectionMode.tailcat) _ensureIdentityLoaded();
    _onConnectionEdit();
  }

  /// The connection is about to change: drop the old answer so the dot cannot
  /// claim the previous credential while a new one is being typed.
  void _onConnectionEdit() {
    context.read<HarnessConnectionProvider>().reset(widget.assistantId);
  }

  Future<void> _confirmConnection() async {
    if (_confirming) return;
    final l10n = AppLocalizations.of(context)!;
    final assistantProvider = context.read<AssistantProvider>();
    final connections = context.read<HarnessConnectionProvider>();
    final assistant = assistantProvider.getById(widget.assistantId);
    if (assistant == null) return;

    final candidate = switch (_mode) {
      HarnessConnectionMode.publicLink => _linkCandidate(l10n, assistant),
      HarnessConnectionMode.tailcat => _tailcatCandidate(l10n, assistant),
    };
    if (candidate == null) return;

    // Prove the connection before storing it: a failing one is never persisted.
    setState(() => _confirming = true);
    final HarnessConnectionResult result;
    try {
      result = await connections.check(candidate);
    } catch (_) {
      if (!mounted) return;
      setState(() => _confirming = false);
      showAppSnackBar(
        context,
        message: l10n.assistantHarnessConnectionFailed,
        type: NotificationType.error,
      );
      return;
    }
    if (!mounted) return;
    setState(() => _confirming = false);

    if (!result.isConnected) {
      // Keep the typed text: the user has to correct it and try again.
      showAppSnackBar(
        context,
        message: harnessConnectionFailureMessage(l10n, result.failure),
        type: NotificationType.error,
      );
      return;
    }

    // The connection is proved: leave the input before the status row can
    // appear beside it. The credential lives in the assistant, not on a screen
    // that may be captured.
    _urlCtrl.clear();
    _tailcatCtrl.clear();
    setState(() {});
    FocusManager.instance.primaryFocus?.unfocus();
    await assistantProvider.updateAssistant(candidate);
    if (!mounted) return;
    setState(() {});
  }

  /// The assistant as it would be saved from the link form, or `null` after
  /// reporting why the text cannot be a link.
  Assistant? _linkCandidate(AppLocalizations l10n, Assistant assistant) {
    final url = _urlCtrl.text.trim();
    if (!_looksLikeWebUiUrl(url)) {
      showAppSnackBar(
        context,
        message: l10n.assistantHarnessInvalidUrl,
        type: NotificationType.warning,
      );
      return null;
    }
    // One connection per assistant: saving this one retires the other
    // transport's credential instead of leaving a second secret behind.
    return assistant.copyWith(
      harnessConnectionMode: HarnessConnectionMode.publicLink,
      harnessUrl: url,
      clearHarnessTailcatAddress: true,
    );
  }

  /// The assistant as it would be saved from the tailcat form, or `null` after
  /// reporting why the text cannot be a tailcat address.
  Assistant? _tailcatCandidate(AppLocalizations l10n, Assistant assistant) {
    final endpoint = parseHarnessTailcatInput(_tailcatCtrl.text);
    if (endpoint == null) {
      showAppSnackBar(
        context,
        message: l10n.assistantHarnessTailcatInvalidAddress,
        type: NotificationType.warning,
      );
      return null;
    }
    return assistant.copyWith(
      harnessConnectionMode: HarnessConnectionMode.tailcat,
      harnessTailcatAddress: endpoint.address,
      harnessTailcatPort: endpoint.port,
      clearHarnessUrl: true,
    );
  }

  Future<void> _confirmDelete() async {
    final l10n = AppLocalizations.of(context)!;
    final assistantProvider = context.read<AssistantProvider>();
    final assistant = assistantProvider.getById(widget.assistantId);
    if (assistant == null) return;
    // Deleting a harness never violates the one-local-assistant rule: the
    // provider refuses that case, and the `deleted != true` branch below warns.

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final cs = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: Text(l10n.assistantSettingsDeleteDialogTitle),
          content: Text(l10n.assistantSettingsDeleteDialogContent),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(l10n.assistantSettingsDeleteDialogCancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(
                l10n.assistantSettingsDeleteDialogConfirm,
                style: TextStyle(color: cs.error),
              ),
            ),
          ],
        );
      },
    );
    if (!mounted || confirmed != true) return;

    // Same order as every other delete path: stop the work, then remove the row.
    await ChatActions.cancelActiveGenerationsForAssistant(assistant.id);
    if (!mounted) return;
    final deleted = await assistantProvider.deleteAssistant(assistant.id);
    if (!mounted) return;
    if (!deleted) {
      showAppSnackBar(
        context,
        message: l10n.assistantSettingsAtLeastOneAssistantRequired,
        type: NotificationType.warning,
      );
      return;
    }
    // The assistant is gone, so the next build leaves the page.
  }

  void _scheduleAutoPop() {
    if (_autoPopScheduled) return;
    _autoPopScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.of(context).maybePop();
    });
  }

  static bool _looksLikeWebUiUrl(String value) {
    if (value.isEmpty) return false;
    final uri = Uri.tryParse(value);
    if (uri == null) return false;
    if (uri.scheme != 'http' && uri.scheme != 'https') return false;
    return uri.host.isNotEmpty;
  }
}

/// The measured state of the saved connection: the one place that answers
/// "is the remote instance there, how fast, and by which path".
///
/// It sits above the credential form because it describes what is stored, while
/// the form below changes it. The refresh action is the explicit re-check; the
/// card also updates itself when the page opens and after the WebUI returns.
class _ConnectionStatusCard extends StatelessWidget {
  const _ConnectionStatusCard({
    required this.l10n,
    required this.phase,
    required this.failure,
    required this.latency,
    required this.relayed,
    required this.relayLabel,
    required this.onOpen,
    required this.onCheck,
  });

  final AppLocalizations l10n;
  final HarnessConnectionPhase phase;
  final HarnessConnectionFailure? failure;
  final Duration? latency;
  final bool? relayed;
  final String? relayLabel;
  final VoidCallback onOpen;
  final VoidCallback onCheck;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final checking = phase == HarnessConnectionPhase.checking;
    final connected = phase == HarnessConnectionPhase.connected;
    final failed = phase == HarnessConnectionPhase.failed;
    final latencyLabel = latency == null
        ? null
        : l10n.assistantHarnessLatencyMs(latency!.inMilliseconds);
    final pathLabel = harnessPathLabel(l10n, relayed, relayLabel);
    final metrics = <String>[
      if (latencyLabel != null) latencyLabel,
      if (pathLabel != null) pathLabel,
    ].join(' · ');

    final status = checking
        ? l10n.assistantHarnessChecking
        : connected
        ? l10n.assistantHarnessConnected
        : failed
        ? harnessConnectionFailureMessage(l10n, failure)
        : '—';

    return SectionCard(
      radius: 14,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.assistantHarnessConnectionStatusTitle,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: AppFontWeights.emphasis,
                  ),
                ),
              ),
              IosIconButton(
                key: const Key('harness-check-connection'),
                icon: Lucide.RefreshCw,
                size: 18,
                minSize: 36,
                enabled: !checking,
                tooltip: l10n.assistantHarnessCheckConnection,
                semanticLabel: l10n.assistantHarnessCheckConnection,
                onTap: onCheck,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            key: connected
                ? const Key('harness-connected-status')
                : const Key('harness-connection-status'),
            children: [
              if (checking)
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: connected
                        ? context.appColors.success
                        : failed
                        ? cs.error
                        : cs.outlineVariant,
                  ),
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  status,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.3,
                    color: connected
                        ? cs.onSurface.withValues(alpha: 0.65)
                        : failed
                        ? cs.error
                        : cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
              ),
            ],
          ),
          if (connected && metrics.isNotEmpty) ...[
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(left: 17),
              child: Text(
                metrics,
                key: const Key('harness-connection-metrics'),
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurface.withValues(alpha: 0.5),
                ),
              ),
            ),
          ],
          if (connected) ...[
            const SizedBox(height: 12),
            _HarnessPrimaryButton(
              key: const Key('harness-open-webui'),
              label: l10n.assistantHarnessOpen,
              busy: false,
              onTap: onOpen,
            ),
          ],
        ],
      ),
    );
  }
}

/// The exclusive "open this Harness when Cuplivo starts" choice.
///
/// The choice is a device preference, not part of the assistant's identity: it
/// names one assistant per device, is validated against the live list at load,
/// and is cleared with the assistant it names.
class _AutoOpenCard extends StatelessWidget {
  const _AutoOpenCard({
    required this.l10n,
    required this.value,
    required this.onChanged,
  });

  final AppLocalizations l10n;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionCard(
          children: [
            IosSwitchRow(
              key: const Key('harness-auto-open-switch'),
              icon: Lucide.Power,
              label: l10n.assistantHarnessAutoOpen,
              value: value,
              onChanged: onChanged,
            ),
          ],
        ),
        IosSectionFooter(text: l10n.assistantHarnessAutoOpenHelp),
      ],
    );
  }
}

/// Avatar + editable name, the same identity row every assistant settings page
/// has, so a harness assistant can be renamed where it got created.
class _IdentityCard extends StatelessWidget {
  const _IdentityCard({
    required this.assistant,
    required this.nameController,
    required this.onNameChanged,
  });

  final Assistant assistant;
  final TextEditingController nameController;
  final ValueChanged<String> onNameChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return SectionCard(
      radius: 14,
      padding: const EdgeInsets.all(16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          AssistantAvatar(assistant: assistant, size: 62),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.assistantEditAssistantNameLabel,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: AppFontWeights.medium,
                    color: cs.onSurface.withValues(alpha: 0.62),
                  ),
                ),
                const SizedBox(height: 8),
                _FilledTextField(
                  controller: nameController,
                  onChanged: onNameChanged,
                  textInputAction: TextInputAction.done,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: AppFontWeights.medium,
                    color: cs.onSurface,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The connection card: method selector, that method's credential field,
/// explanation and the prove-and-save button.
class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({
    required this.l10n,
    required this.mode,
    required this.onModeChanged,
    required this.urlController,
    required this.tailcatController,
    required this.confirming,
    required this.onFieldChanged,
    required this.onConfirm,
    required this.onScan,
  });

  final AppLocalizations l10n;
  final HarnessConnectionMode mode;
  final ValueChanged<HarnessConnectionMode> onModeChanged;
  final TextEditingController urlController;
  final TextEditingController tailcatController;
  final bool confirming;
  final VoidCallback onFieldChanged;
  final VoidCallback onConfirm;

  /// Opens the QR scanner; `null` on platforms without one.
  final VoidCallback? onScan;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isLink = mode == HarnessConnectionMode.publicLink;
    return SectionCard(
      radius: 14,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.assistantHarnessConnectionMethodLabel,
            style: TextStyle(fontSize: 16, fontWeight: AppFontWeights.emphasis),
          ),
          const SizedBox(height: 12),
          _HarnessMethodSelector(mode: mode, onChanged: onModeChanged),
          if (!isLink) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              decoration: BoxDecoration(
                color: context.appColors.surfaceFill,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(Lucide.Package, size: 15, color: cs.primary),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l10n.assistantHarnessTailcatPluginNote,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.35,
                        color: cs.onSurface.withValues(alpha: 0.62),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          Text(
            isLink
                ? l10n.assistantHarnessWebUiUrlLabel
                : l10n.assistantHarnessTailcatAddressLabel,
            style: TextStyle(
              fontSize: 13,
              fontWeight: AppFontWeights.medium,
              color: cs.onSurface.withValues(alpha: 0.62),
            ),
          ),
          const SizedBox(height: 8),
          if (isLink)
            _FilledTextField(
              key: const Key('harness-url-field'),
              controller: urlController,
              onChanged: (_) => onFieldChanged(),
              onSubmitted: (_) => onConfirm(),
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.done,
              autocorrect: false,
              enableSuggestions: false,
              hintText: l10n.assistantHarnessWebUiUrlHint,
              style: TextStyle(
                fontSize: 15,
                fontWeight: AppFontWeights.medium,
                color: cs.onSurface,
              ),
            )
          else
            _FilledTextField(
              key: const Key('harness-tailcat-field'),
              controller: tailcatController,
              onChanged: (_) => onFieldChanged(),
              onSubmitted: (_) => onConfirm(),
              keyboardType: TextInputType.text,
              textInputAction: TextInputAction.done,
              autocorrect: false,
              enableSuggestions: false,
              hintText: l10n.assistantHarnessTailcatAddressHint,
              style: TextStyle(
                fontSize: 15,
                fontWeight: AppFontWeights.medium,
                color: cs.onSurface,
              ),
            ),
          const SizedBox(height: 10),
          Text(
            isLink
                ? l10n.assistantHarnessWebUiUrlHelper
                : l10n.assistantHarnessTailcatAddressHelper,
            style: TextStyle(
              fontSize: 13,
              height: 1.35,
              color: cs.onSurface.withValues(alpha: 0.55),
            ),
          ),
          if (!isLink && onScan != null) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: IosTextButton(
                key: const Key('harness-tailcat-scan'),
                label: l10n.assistantHarnessTailcatScanButton,
                icon: Lucide.Camera,
                onPressed: onScan,
              ),
            ),
          ],
          const SizedBox(height: 16),
          _HarnessPrimaryButton(
            key: const Key('harness-confirm-button'),
            label: confirming
                ? l10n.assistantHarnessChecking
                : l10n.assistantHarnessConfirm,
            busy: confirming,
            onTap: onConfirm,
          ),
        ],
      ),
    );
  }
}

/// The two transports, as one exclusive choice.
///
/// A pill pair rather than a dropdown: two options fit on one line, and the
/// field below changes with the choice, so the relation has to stay visible.
class _HarnessMethodSelector extends StatelessWidget {
  const _HarnessMethodSelector({required this.mode, required this.onChanged});

  final HarnessConnectionMode mode;
  final ValueChanged<HarnessConnectionMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(
            child: _HarnessMethodPill(
              key: const Key('harness-method-link'),
              label: l10n.assistantHarnessMethodLink,
              selected: mode == HarnessConnectionMode.publicLink,
              onTap: () => onChanged(HarnessConnectionMode.publicLink),
            ),
          ),
          Expanded(
            child: _HarnessMethodPill(
              key: const Key('harness-method-tailcat'),
              label: l10n.assistantHarnessMethodTailcat,
              selected: mode == HarnessConnectionMode.tailcat,
              onTap: () => onChanged(HarnessConnectionMode.tailcat),
            ),
          ),
        ],
      ),
    );
  }
}

class _HarnessMethodPill extends StatelessWidget {
  const _HarnessMethodPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final foreground = selected
        ? cs.onPrimary
        : cs.onSurface.withValues(alpha: 0.72);
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? cs.primary : Colors.transparent,
            borderRadius: BorderRadius.circular(9),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14,
              fontWeight: AppFontWeights.medium,
              color: foreground,
            ),
          ),
        ),
      ),
    );
  }
}

/// Filled field on the card's own surface — the input shape used across the
/// app's settings pages, sized for a one-line URL or name.
class _FilledTextField extends StatelessWidget {
  const _FilledTextField({
    super.key,
    required this.controller,
    this.onChanged,
    this.onSubmitted,
    this.hintText,
    this.keyboardType,
    this.textInputAction,
    this.autocorrect = true,
    this.enableSuggestions = true,
    this.style,
  });

  final TextEditingController controller;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final String? hintText;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final bool autocorrect;
  final bool enableSuggestions;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      constraints: const BoxConstraints(minHeight: 44),
      alignment: Alignment.centerLeft,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(10),
      ),
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        onSubmitted: onSubmitted,
        keyboardType: keyboardType,
        textInputAction: textInputAction,
        autocorrect: autocorrect,
        enableSuggestions: enableSuggestions,
        smartDashesType: autocorrect ? null : SmartDashesType.disabled,
        smartQuotesType: autocorrect ? null : SmartQuotesType.disabled,
        style: style,
        decoration: InputDecoration(
          isCollapsed: true,
          border: InputBorder.none,
          hintText: hintText,
          hintStyle: TextStyle(
            fontSize: 15,
            fontWeight: AppFontWeights.medium,
            color: cs.onSurface.withValues(alpha: 0.45),
          ),
        ),
      ),
    );
  }
}

/// Full-width primary action with an in-place progress state.
///
/// Two actions on this page are primary in their own card: saving a typed
/// credential (waiting is part of it) and opening the proved WebUI. They share
/// the same shape so neither has to look like a secondary text link.
class _HarnessPrimaryButton extends StatefulWidget {
  const _HarnessPrimaryButton({
    super.key,
    required this.label,
    required this.busy,
    required this.onTap,
  });

  final String label;
  final bool busy;
  final VoidCallback onTap;

  @override
  State<_HarnessPrimaryButton> createState() => _HarnessPrimaryButtonState();
}

class _HarnessPrimaryButtonState extends State<_HarnessPrimaryButton> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed != value) setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      enabled: !widget.busy,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: widget.busy ? null : (_) => _setPressed(true),
        onTapUp: widget.busy ? null : (_) => _setPressed(false),
        onTapCancel: () => _setPressed(false),
        onTap: widget.busy
            ? null
            : () {
                Haptics.soft();
                widget.onTap();
              },
        child: AnimatedScale(
          scale: _pressed ? 0.98 : 1.0,
          duration: const Duration(milliseconds: 110),
          curve: Curves.easeOutCubic,
          child: Container(
            width: double.infinity,
            height: 48,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: cs.primary,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.busy) ...[
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(cs.onPrimary),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Flexible(
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: cs.onPrimary,
                      fontSize: 16,
                      fontWeight: AppFontWeights.semibold,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The client half of the ds-hu plugin's allow-list: the public key this
/// install presents, ready to copy into the plugin's Security section.
///
/// The key is public by definition (the server checks it during the tailcat
/// handshake), so unlike the address it is safe to render, copy and capture.
class _TailcatAccessCard extends StatelessWidget {
  const _TailcatAccessCard({
    required this.l10n,
    required this.identity,
    required this.failed,
    required this.onRetry,
    required this.onCopy,
  });

  final AppLocalizations l10n;
  final HarnessTailcatIdentity? identity;
  final bool failed;
  final VoidCallback onRetry;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final helperStyle = TextStyle(
      fontSize: 13,
      height: 1.35,
      color: cs.onSurface.withValues(alpha: 0.55),
    );
    return SectionCard(
      radius: 14,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.assistantHarnessTailcatKeyLabel,
            style: TextStyle(fontSize: 16, fontWeight: AppFontWeights.emphasis),
          ),
          const SizedBox(height: 10),
          if (identity == null && !failed)
            Row(
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: cs.primary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    l10n.assistantHarnessTailcatKeyPreparing,
                    style: helperStyle,
                  ),
                ),
              ],
            )
          else if (identity == null)
            Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.assistantHarnessTailcatKeyFailed,
                    style: helperStyle,
                  ),
                ),
                IosTextButton(
                  key: const Key('harness-tailcat-key-retry'),
                  label: l10n.assistantHarnessRetry,
                  icon: Lucide.RotateCw,
                  onPressed: onRetry,
                ),
              ],
            )
          else
            Container(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
              decoration: BoxDecoration(
                color: context.appColors.surfaceFill,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: SelectableText(
                      identity!.publicKey,
                      key: const Key('harness-tailcat-public-key'),
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12.5,
                        height: 1.4,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                  IosIconButton(
                    key: const Key('harness-tailcat-copy-key'),
                    icon: Lucide.Copy,
                    size: 18,
                    minSize: 40,
                    semanticLabel: l10n.assistantHarnessTailcatKeyLabel,
                    onTap: onCopy,
                  ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          Text(l10n.assistantHarnessTailcatKeyHelper, style: helperStyle),
        ],
      ),
    );
  }
}
