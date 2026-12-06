import 'package:flutter/material.dart';

import '../../core/models/assistant.dart';
import 'pages/harness_settings_page.dart';
import 'pages/harness_web_page.dart';

/// Opens the connection settings for a DeepSeek Harness assistant.
Future<void> openHarnessSettings(BuildContext context, String assistantId) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => HarnessSettingsPage(assistantId: assistantId),
    ),
  );
}

/// Opens a connected DeepSeek Harness: its own WebUI, with Cuplivo's return bar
/// on top.
Future<void> openHarnessWebUi(BuildContext context, String assistantId) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute(builder: (_) => HarnessWebPage(assistantId: assistantId)),
  );
}

/// The route "go to this harness" resolves to.
///
/// Separate from the context-taking helpers because the launch path owns the
/// root navigator instead of a page's [BuildContext], and it must choose the
/// same destination: a configured harness opens its WebUI, an unconfigured one
/// opens the page that configures it.
Route<void> harnessRouteForAssistant(Assistant assistant) {
  return MaterialPageRoute<void>(
    builder: (_) => assistant.hasHarnessConnection
        ? HarnessWebPage(assistantId: assistant.id)
        : HarnessSettingsPage(assistantId: assistant.id),
  );
}

/// The one entry point for "go to this harness": a connection that was never
/// set up opens the page that sets it, instead of an empty view.
Future<void> openHarnessForAssistant(
  BuildContext context,
  Assistant assistant,
) {
  return Navigator.of(context).push<void>(harnessRouteForAssistant(assistant));
}
