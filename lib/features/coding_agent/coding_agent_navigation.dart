import 'package:flutter/material.dart';

import '../../core/models/assistant.dart';
import 'pages/coding_agent_pairing_page.dart';
import 'pages/coding_agent_workbench_page.dart';

/// Opens the pairing page for a coding-agent host assistant: the place its
/// connection is proved and stored before anything is persisted.
Future<void> openCodingAgentPairing(BuildContext context, String assistantId) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => CodingAgentPairingPage(assistantId: assistantId),
    ),
  );
}

/// Opens the read-only workbench for a paired host (P3): agents directory
/// plus the selected agent's timeline.
Future<void> openCodingAgentWorkbench(
  BuildContext context,
  String assistantId,
) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => CodingAgentWorkbenchPage(assistantId: assistantId),
    ),
  );
}

/// The one entry point for "go to this host": a host that was never paired
/// opens the pairing page instead of an empty view; a paired host opens
/// its workbench (the connection settings stay one tap away from there).
Future<void> openCodingAgentForAssistant(
  BuildContext context,
  Assistant assistant,
) {
  final host = assistant.codingAgentHost;
  if (host == null || !host.hasTransports) {
    return openCodingAgentPairing(context, assistant.id);
  }
  return openCodingAgentWorkbench(context, assistant.id);
}

/// Opens the host settings page (connection section in P2; the remaining
/// sections land with their phases, plan §6.4).
Future<void> openCodingAgentSettings(BuildContext context, String assistantId) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => CodingAgentPairingPage(assistantId: assistantId),
    ),
  );
}
