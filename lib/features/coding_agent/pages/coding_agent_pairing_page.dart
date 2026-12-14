import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/assistant.dart';
import '../../../core/models/coding_agent_host.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/coding_agent_host_provider.dart';
import '../../../core/services/coding_agent/connection_factory.dart';
import '../../../core/services/coding_agent/local_daemon_detector.dart';
import '../../../core/services/haptics.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../../home/controllers/chat_actions.dart';
import '../../scan/pages/qr_scan_page.dart';
import '../models/pairing_input.dart';

/// Pairing + connection settings for one [AssistantKind.codingAgentHost]
/// assistant (plan §6.1/§6.4, P2 scope: the 连接 section).
///
/// Symmetric with `HarnessSettingsPage`: the identity (name) is seeded once;
/// credential fields are never seeded from storage (a pasted pairing link and
/// the daemon password are capabilities, not display text); and a connection
/// is proved before it is saved — [CodingAgentHostProvider.proveAndStore]
/// only persists a host the daemon itself accepted.
///
/// Methods: 扫码/粘贴配对链接 (relay), 直连地址, tailcat 地址, and — desktop
/// only — 本机 daemon detection (D3: connect only, never bundled/started).
/// The stored host keeps the transports it was paired with; re-pairing
/// replaces them through the same prove-then-save path.
class CodingAgentPairingPage extends StatefulWidget {
  const CodingAgentPairingPage({
    super.key,
    required this.assistantId,
    this.scanQrCode,
    this.localDetector,
    this.localDetectionEnabled,
  });

  final String assistantId;

  /// Test seam for the QR scanner: production leaves it null and pushes the
  /// shared [QrScanPage]; widget tests return a payload without a camera.
  final Future<String?> Function(BuildContext context)? scanQrCode;

  /// Test seam for local-daemon detection; production uses the real one.
  final LocalCodingAgentDaemonDetector? localDetector;

  /// Whether the 本机 method is offered. Production: desktop builds only
  /// (the page itself is the gate, plan D3); tests pass it explicitly.
  final bool? localDetectionEnabled;

  @override
  State<CodingAgentPairingPage> createState() => _CodingAgentPairingPageState();
}

enum _PairingMethod { link, direct, tailcat, local }

class _CodingAgentPairingPageState extends State<CodingAgentPairingPage> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _linkCtrl = TextEditingController();
  final TextEditingController _directCtrl = TextEditingController();
  final TextEditingController _tailcatCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();

  _PairingMethod _method = _PairingMethod.link;
  bool _seeded = false;
  bool _confirming = false;
  bool _probeOnOpenScheduled = false;
  bool _autoPopScheduled = false;
  bool _localBusy = false;
  LocalCodingAgentDaemon? _detectedLocal;
  bool _localChecked = false;

  bool get _localOffered =>
      widget.localDetectionEnabled ??
      (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.macOS ||
              defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.linux));

  LocalCodingAgentDaemonDetector get _detector =>
      widget.localDetector ?? const LocalCodingAgentDaemonDetector();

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
    final host = assistant.codingAgentHost;
    if (host != null && host.hasTransports && _localOffered) {
      _method = host.transports.any((t) => t is LocalCodingAgentTransport)
          ? _PairingMethod.local
          : _method;
    }
    _scheduleStoredHostProbe();
  }

  /// A paired host is re-proved every time the page opens: remembered
  /// "connected" would lie about a daemon that restarted or moved.
  void _scheduleStoredHostProbe() {
    if (_probeOnOpenScheduled) return;
    _probeOnOpenScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _probeOnOpenScheduled = false;
      if (!mounted) return;
      final assistant = context.read<AssistantProvider>().getById(
        widget.assistantId,
      );
      if (assistant == null) return;
      final host = assistant.codingAgentHost;
      if (host == null || !host.hasTransports) return;
      unawaited(context.read<CodingAgentHostProvider>().probeNow(assistant.id));
    });
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _linkCtrl.dispose();
    _directCtrl.dispose();
    _tailcatCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final assistant = context.watch<AssistantProvider>().getById(
      widget.assistantId,
    );
    if (assistant == null) {
      _scheduleAutoPop();
      return const Scaffold(body: SizedBox.shrink());
    }

    final connections = context.watch<CodingAgentHostProvider>();
    final phase = connections.phaseOf(assistant.id);
    final confirming = _confirming || phase == HostPhase.connecting;
    final host = assistant.codingAgentHost;
    final connected = phase == HostPhase.connected;
    final needsAuth = phase == HostPhase.needsAuth;
    final needsUpgrade = phase == HostPhase.needsUpgrade;
    final relayWithoutPassword =
        host != null &&
        !host.passwordRequired &&
        host.transports.any((t) => t is RelayCodingAgentTransport);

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
              : l10n.codingAgentHostDefaultName,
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
                  nameController: _nameCtrl,
                  onNameChanged: _onNameChanged,
                ),
                const SizedBox(height: 14),
                _ConnectionCard(
                  l10n: l10n,
                  method: _method,
                  onMethodChanged: _onMethodChanged,
                  localOffered: _localOffered,
                  linkController: _linkCtrl,
                  directController: _directCtrl,
                  tailcatController: _tailcatCtrl,
                  passwordController: _passwordCtrl,
                  showPassword:
                      _method == _PairingMethod.direct ||
                      _method == _PairingMethod.link ||
                      needsAuth,
                  confirming: confirming,
                  connected: connected,
                  needsAuth: needsAuth,
                  needsUpgrade: needsUpgrade,
                  relayWithoutPassword: relayWithoutPassword,
                  onFieldChanged: _onConnectionEdit,
                  onConfirm: _confirmConnection,
                  onScan: _method == _PairingMethod.link && _canScanQr
                      ? _scanLink
                      : null,
                  detectedLocal: _detectedLocal,
                  localChecked: _localChecked,
                  localBusy: _localBusy,
                  onDetectLocal: _localOffered ? _detectLocal : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static bool get _canScanQr =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  Future<void> _scanLink() async {
    final scan = widget.scanQrCode;
    final code = scan != null ? await scan(context) : await _pushScanPage();
    if (!mounted || code == null) return;
    final text = code.trim();
    if (text.isEmpty) return;
    // A scan is a paste: fill the field, drop the previous answer, and run
    // the same prove-then-save path the confirm button runs.
    _linkCtrl.text = text;
    _onConnectionEdit();
    await _confirmConnection();
  }

  Future<String?> _pushScanPage() {
    return Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const QrScanPage()));
  }

  void _onNameChanged(String value) {
    final assistantProvider = context.read<AssistantProvider>();
    final assistant = assistantProvider.getById(widget.assistantId);
    if (assistant == null) return;
    unawaited(
      assistantProvider.updateAssistant(assistant.copyWith(name: value)),
    );
  }

  void _onMethodChanged(_PairingMethod method) {
    if (method == _method) return;
    Haptics.soft();
    setState(() => _method = method);
    _onConnectionEdit();
    if (method == _PairingMethod.local && !_localChecked) {
      unawaited(_detectLocal());
    }
  }

  /// The connection is about to change: drop the old answer so the dot
  /// cannot claim the previous host while new text is being typed.
  void _onConnectionEdit() {
    context.read<CodingAgentHostProvider>().reset(widget.assistantId);
  }

  Future<void> _detectLocal() async {
    if (_localBusy) return;
    setState(() => _localBusy = true);
    try {
      final daemon = await _detector.detect();
      if (!mounted) return;
      setState(() {
        _detectedLocal = daemon;
        _localChecked = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _detectedLocal = null;
        _localChecked = true;
      });
    } finally {
      if (mounted) setState(() => _localBusy = false);
    }
  }

  Future<void> _confirmConnection() async {
    if (_confirming) return;
    final l10n = AppLocalizations.of(context)!;
    final assistantProvider = context.read<AssistantProvider>();
    final connections = context.read<CodingAgentHostProvider>();
    final assistant = assistantProvider.getById(widget.assistantId);
    if (assistant == null) return;

    final candidate = _candidate(l10n);
    if (candidate == null) return;

    setState(() => _confirming = true);
    try {
      final result = await connections.proveAndStore(
        assistant,
        candidate.host,
        password: candidate.password,
      );
      if (!mounted) return;
      if (!result.success) {
        showAppSnackBar(
          context,
          message: _failureMessage(l10n, result.failure),
          type: NotificationType.error,
        );
        return;
      }
      // Proved: the credential text leaves the screen (the password lives
      // in the device-local store, the link in the payload as transports).
      _linkCtrl.clear();
      _directCtrl.clear();
      _tailcatCtrl.clear();
      _passwordCtrl.clear();
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() {});
    } catch (_) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        message: l10n.codingAgentHostConnectionFailed,
        type: NotificationType.error,
      );
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  /// The candidate host (and any password to prove with) from the current
  /// form, or `null` after reporting why the text cannot pair.
  ({CodingAgentHost host, String? password})? _candidate(
    AppLocalizations l10n,
  ) {
    final provider = context.read<CodingAgentHostProvider>();
    // Editing invalidates the stored answer before we build the candidate.
    provider.reset(widget.assistantId);

    switch (_method) {
      case _PairingMethod.link:
        final input = parseCodingAgentPairingInput(_linkCtrl.text);
        if (input is! RelayPairingInput) {
          _warn(l10n.codingAgentHostInvalidLink);
          return null;
        }
        final password = _passwordCtrl.text.trim().isEmpty
            ? input.password
            : _passwordCtrl.text.trim();
        return (host: input.toHostCandidate(), password: password);
      case _PairingMethod.direct:
        final input = parseCodingAgentPairingInput(_directCtrl.text);
        if (input is! DirectPairingInput) {
          _warn(l10n.codingAgentHostInvalidDirect);
          return null;
        }
        final host = input.toHostCandidate();
        return (
          host: host,
          password: _passwordCtrl.text.trim().isEmpty
              ? input.password
              : _passwordCtrl.text.trim(),
        );
      case _PairingMethod.tailcat:
        final input = parseCodingAgentPairingInput(_tailcatCtrl.text);
        if (input is! TailcatPairingInput) {
          _warn(l10n.codingAgentHostInvalidTailcat);
          return null;
        }
        return (host: input.toHostCandidate(), password: null);
      case _PairingMethod.local:
        final daemon = _detectedLocal;
        if (daemon == null) {
          _warn(l10n.codingAgentHostLocalNotRunning);
          return null;
        }
        // serverId is filled from the proved server_info by proveAndStore;
        // the listen target and home are recorded so a later re-detection
        // can find the same daemon again.
        return (
          host: CodingAgentHost(
            serverId: '',
            transports: <CodingAgentTransport>[
              LocalCodingAgentTransport(
                listen: daemon.listen,
                paseoHome: daemon.paseoHome,
              ),
            ],
          ),
          password: null,
        );
    }
  }

  void _warn(String message) {
    showAppSnackBar(context, message: message, type: NotificationType.warning);
  }

  String _failureMessage(
    AppLocalizations l10n,
    CodingAgentConnectionFailure? failure,
  ) {
    return switch (failure) {
      CodingAgentConnectionFailure.invalidInput =>
        l10n.codingAgentHostInvalidInput,
      CodingAgentConnectionFailure.unreachable =>
        l10n.codingAgentHostUnreachable,
      CodingAgentConnectionFailure.needsPassword =>
        l10n.codingAgentHostNeedsPassword,
      CodingAgentConnectionFailure.incorrectPassword =>
        l10n.codingAgentHostIncorrectPassword,
      CodingAgentConnectionFailure.incompatibleProtocol =>
        l10n.codingAgentHostIncompatible,
      CodingAgentConnectionFailure.needsUpgrade =>
        l10n.codingAgentHostNeedsUpgrade,
      CodingAgentConnectionFailure.protectedHandshakeFailed =>
        l10n.codingAgentHostProtectedFailed,
      CodingAgentConnectionFailure.identityMismatch =>
        l10n.codingAgentHostIdentityMismatch,
      CodingAgentConnectionFailure.unknown ||
      null => l10n.codingAgentHostConnectionFailed,
    };
  }

  Future<void> _confirmDelete() async {
    final l10n = AppLocalizations.of(context)!;
    final assistantProvider = context.read<AssistantProvider>();
    final assistant = assistantProvider.getById(widget.assistantId);
    if (assistant == null) return;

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

    await ChatActions.cancelActiveGenerationsForAssistant(assistant.id);
    if (!mounted) return;
    // Forget first: the live connection and the device-local password go
    // with the row (D2), before the row itself disappears.
    context.read<CodingAgentHostProvider>().forget(assistant.id);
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
  }

  void _scheduleAutoPop() {
    if (_autoPopScheduled) return;
    _autoPopScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.of(context).maybePop();
    });
  }
}

/// The connection card: method selector, that method's field(s), password
/// (link/direct methods), prove-and-save button, and the status line for
/// the stored host's last verdict.
class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({
    required this.l10n,
    required this.method,
    required this.onMethodChanged,
    required this.localOffered,
    required this.linkController,
    required this.directController,
    required this.tailcatController,
    required this.passwordController,
    required this.showPassword,
    required this.confirming,
    required this.connected,
    required this.needsAuth,
    required this.needsUpgrade,
    required this.relayWithoutPassword,
    required this.onFieldChanged,
    required this.onConfirm,
    required this.onScan,
    required this.detectedLocal,
    required this.localChecked,
    required this.localBusy,
    required this.onDetectLocal,
  });

  final AppLocalizations l10n;
  final _PairingMethod method;
  final ValueChanged<_PairingMethod> onMethodChanged;
  final bool localOffered;
  final TextEditingController linkController;
  final TextEditingController directController;
  final TextEditingController tailcatController;
  final TextEditingController passwordController;
  final bool showPassword;
  final bool confirming;
  final bool connected;
  final bool needsAuth;
  final bool needsUpgrade;
  final bool relayWithoutPassword;
  final VoidCallback onFieldChanged;
  final VoidCallback onConfirm;
  final VoidCallback? onScan;
  final LocalCodingAgentDaemon? detectedLocal;
  final bool localChecked;
  final bool localBusy;
  final VoidCallback? onDetectLocal;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SectionCard(
      radius: 14,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.codingAgentHostConnectionMethodLabel,
            style: TextStyle(fontSize: 16, fontWeight: AppFontWeights.emphasis),
          ),
          const SizedBox(height: 12),
          _MethodSelector(
            method: method,
            localOffered: localOffered,
            onChanged: onMethodChanged,
          ),
          const SizedBox(height: 16),
          switch (method) {
            _PairingMethod.link => _linkSection(cs),
            _PairingMethod.direct => _directSection(cs),
            _PairingMethod.tailcat => _tailcatSection(cs),
            _PairingMethod.local => _localSection(cs),
          },
          if (showPassword && method != _PairingMethod.tailcat) ...[
            const SizedBox(height: 12),
            Text(
              l10n.codingAgentHostPasswordLabel,
              style: TextStyle(
                fontSize: 13,
                fontWeight: AppFontWeights.medium,
                color: cs.onSurface.withValues(alpha: 0.62),
              ),
            ),
            const SizedBox(height: 8),
            _FilledTextField(
              key: const Key('coding-agent-password-field'),
              controller: passwordController,
              onChanged: (_) => onFieldChanged(),
              onSubmitted: (_) => onConfirm(),
              hintText: l10n.codingAgentHostPasswordHint,
              obscureText: true,
              style: TextStyle(
                fontSize: 15,
                fontWeight: AppFontWeights.medium,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              l10n.codingAgentHostPasswordHelper,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: cs.onSurface.withValues(alpha: 0.62),
              ),
            ),
          ],
          if (relayWithoutPassword) ...[
            const SizedBox(height: 12),
            _NoteRow(
              icon: Lucide.ShieldAlert,
              text: l10n.codingAgentHostRelayNoPasswordWarning,
            ),
          ],
          const SizedBox(height: 16),
          _ConfirmButton(
            key: const Key('coding-agent-confirm'),
            label: connected
                ? l10n.codingAgentHostConnected
                : l10n.codingAgentHostConfirm,
            confirming: confirming,
            onTap: onConfirm,
          ),
          if (connected || needsAuth || needsUpgrade) ...[
            const SizedBox(height: 10),
            _StatusRow(
              connected: connected,
              needsAuth: needsAuth,
              needsUpgrade: needsUpgrade,
              l10n: l10n,
            ),
          ],
        ],
      ),
    );
  }

  Widget _linkSection(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.codingAgentHostLinkLabel,
          style: TextStyle(
            fontSize: 13,
            fontWeight: AppFontWeights.medium,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
        const SizedBox(height: 8),
        _FilledTextField(
          key: const Key('coding-agent-link-field'),
          controller: linkController,
          onChanged: (_) => onFieldChanged(),
          onSubmitted: (_) => onConfirm(),
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.done,
          autocorrect: false,
          enableSuggestions: false,
          hintText: l10n.codingAgentHostLinkHint,
          suffixIcon: onScan == null
              ? null
              : IconButton(
                  key: const Key('coding-agent-scan'),
                  icon: const Icon(Lucide.Camera, size: 18),
                  onPressed: onScan,
                ),
          style: TextStyle(
            fontSize: 15,
            fontWeight: AppFontWeights.medium,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          l10n.codingAgentHostLinkHelper,
          style: TextStyle(
            fontSize: 12.5,
            height: 1.35,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
      ],
    );
  }

  Widget _directSection(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.codingAgentHostDirectLabel,
          style: TextStyle(
            fontSize: 13,
            fontWeight: AppFontWeights.medium,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
        const SizedBox(height: 8),
        _FilledTextField(
          key: const Key('coding-agent-direct-field'),
          controller: directController,
          onChanged: (_) => onFieldChanged(),
          onSubmitted: (_) => onConfirm(),
          keyboardType: TextInputType.text,
          textInputAction: TextInputAction.done,
          autocorrect: false,
          enableSuggestions: false,
          hintText: l10n.codingAgentHostDirectHint,
          style: TextStyle(
            fontSize: 15,
            fontWeight: AppFontWeights.medium,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          l10n.codingAgentHostDirectHelper,
          style: TextStyle(
            fontSize: 12.5,
            height: 1.35,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
      ],
    );
  }

  Widget _tailcatSection(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.codingAgentHostTailcatLabel,
          style: TextStyle(
            fontSize: 13,
            fontWeight: AppFontWeights.medium,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
        const SizedBox(height: 8),
        _FilledTextField(
          key: const Key('coding-agent-tailcat-field'),
          controller: tailcatController,
          onChanged: (_) => onFieldChanged(),
          onSubmitted: (_) => onConfirm(),
          keyboardType: TextInputType.text,
          textInputAction: TextInputAction.done,
          autocorrect: false,
          enableSuggestions: false,
          hintText: l10n.codingAgentHostTailcatHint,
          style: TextStyle(
            fontSize: 15,
            fontWeight: AppFontWeights.medium,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          l10n.codingAgentHostTailcatHelper,
          style: TextStyle(
            fontSize: 12.5,
            height: 1.35,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
      ],
    );
  }

  Widget _localSection(ColorScheme cs) {
    final daemon = detectedLocal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.codingAgentHostLocalLabel,
          style: TextStyle(
            fontSize: 13,
            fontWeight: AppFontWeights.medium,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
        const SizedBox(height: 8),
        if (daemon != null)
          _NoteRow(
            icon: Lucide.CheckCircle,
            text: l10n.codingAgentHostLocalFound(daemon.listen),
          )
        else if (localChecked)
          _NoteRow(icon: Lucide.info, text: l10n.codingAgentHostLocalNotRunning)
        else
          _NoteRow(icon: Lucide.info, text: l10n.codingAgentHostLocalChecking),
        const SizedBox(height: 10),
        TextButton.icon(
          key: const Key('coding-agent-detect-local'),
          onPressed: localBusy ? null : onDetectLocal,
          icon: const Icon(Lucide.RefreshCw, size: 16),
          label: Text(l10n.codingAgentHostLocalRecheck),
        ),
      ],
    );
  }
}

class _MethodSelector extends StatelessWidget {
  const _MethodSelector({
    required this.method,
    required this.localOffered,
    required this.onChanged,
  });

  final _PairingMethod method;
  final bool localOffered;
  final ValueChanged<_PairingMethod> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final methods = <_PairingMethod>[
      _PairingMethod.link,
      _PairingMethod.direct,
      _PairingMethod.tailcat,
      if (localOffered) _PairingMethod.local,
    ];
    // Four segments do not fit the harness two-pill row: lay them out as a
    // 2×2 grid of equal pills (same visual language, same height).
    return Column(
      children: [
        for (var row = 0; row < (methods.length + 1) ~/ 2; row++) ...[
          if (row > 0) const SizedBox(height: 8),
          Row(
            children: [
              for (var col = 0; col < 2; col++) ...[
                if (col > 0) const SizedBox(width: 8),
                Expanded(child: _cell(row * 2 + col, methods, l10n)),
              ],
            ],
          ),
        ],
      ],
    );
  }

  Widget _cell(int index, List<_PairingMethod> methods, AppLocalizations l10n) {
    if (index >= methods.length) return const SizedBox.shrink();
    final m = methods[index];
    return _MethodPill(
      key: Key('coding-agent-method-${m.name}'),
      label: _labelFor(l10n, m),
      selected: method == m,
      onTap: () => onChanged(m),
    );
  }

  String _labelFor(AppLocalizations l10n, _PairingMethod method) =>
      switch (method) {
        _PairingMethod.link => l10n.codingAgentHostMethodLink,
        _PairingMethod.direct => l10n.codingAgentHostMethodDirect,
        _PairingMethod.tailcat => l10n.codingAgentHostMethodTailcat,
        _PairingMethod.local => l10n.codingAgentHostMethodLocal,
      };
}

class _MethodPill extends StatelessWidget {
  const _MethodPill({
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
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 36,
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
            fontSize: 13,
            fontWeight: AppFontWeights.medium,
            color: selected
                ? cs.onPrimary
                : cs.onSurface.withValues(alpha: 0.72),
          ),
        ),
      ),
    );
  }
}

class _NoteRow extends StatelessWidget {
  const _NoteRow({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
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
            child: Icon(icon, size: 15, color: cs.primary),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: cs.onSurface.withValues(alpha: 0.62),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({
    required this.connected,
    required this.needsAuth,
    required this.needsUpgrade,
    required this.l10n,
  });

  final bool connected;
  final bool needsAuth;
  final bool needsUpgrade;
  final AppLocalizations l10n;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (String text, Color color) = connected
        ? (l10n.codingAgentHostConnected, context.appColors.success)
        : needsAuth
        ? (l10n.codingAgentHostNeedsAuthStatus, cs.error)
        : (l10n.codingAgentHostNeedsUpgradeStatus, cs.error);
    return Row(
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(shape: BoxShape.circle, color: color),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 13, color: cs.onSurface),
          ),
        ),
      ],
    );
  }
}

/// Avatar + editable name, the same identity row every assistant settings
/// page has (mirrors the harness page's identity card).
class _IdentityCard extends StatelessWidget {
  const _IdentityCard({
    required this.nameController,
    required this.onNameChanged,
  });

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
          const SizedBox(width: 62, height: 62),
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
    this.obscureText = false,
    this.suffixIcon,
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
  final bool obscureText;
  final Widget? suffixIcon;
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
        obscureText: obscureText,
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
          suffixIcon: suffixIcon,
          suffixIconConstraints: const BoxConstraints(
            minWidth: 36,
            minHeight: 36,
          ),
        ),
      ),
    );
  }
}

/// Full-width primary action, mirroring the harness settings page: the
/// request is a proof of the credential just pasted, so the button is
/// where the waiting happens.
class _ConfirmButton extends StatefulWidget {
  const _ConfirmButton({
    super.key,
    required this.label,
    required this.confirming,
    required this.onTap,
  });

  final String label;
  final bool confirming;
  final VoidCallback onTap;

  @override
  State<_ConfirmButton> createState() => _ConfirmButtonState();
}

class _ConfirmButtonState extends State<_ConfirmButton> {
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: widget.confirming ? null : widget.onTap,
      child: Container(
        height: 46,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: widget.confirming ? 0.6 : 1),
          borderRadius: BorderRadius.circular(12),
        ),
        child: widget.confirming
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Text(
                widget.label,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: AppFontWeights.semibold,
                  color: cs.onPrimary,
                ),
              ),
      ),
    );
  }
}
