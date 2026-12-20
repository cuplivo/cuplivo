import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_page_engines.dart';
import '../../../core/services/plugins/plugin_page_context.dart';
import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/responsive/screen_type_helper.dart';
import '../../side_panel/desktop_side_panel_controller.dart';
import '../pages/plugin_panel_page.dart';
import '../providers/plugin_provider.dart';
import 'plugin_tool_context.dart';

/// Opens one plugin tool's page for the conversation that call belongs to.
///
/// One page per conversation (round A11d): a second call focuses the tab that is
/// already there instead of loading another copy. Desktop puts it in the side
/// panel; a phone pushes the page as a route.
///
/// Returns whether a page is actually on screen for this call. A caller that
/// blocks a tool call on the page must cancel when it is false: the call would
/// otherwise wait for an answer nobody can give.
///
/// One implementation because two callers must open the *same* page the same
/// way: the result card's entry (a finished call) and a `wait` tool (a call that
/// is still blocking — round A11g). A second copy of this would drift into two
/// ideas of where a plugin page lives.
Future<bool> openPluginToolPage(
  BuildContext context,
  PluginProvider provider, {
  required PluginSummary summary,
  required PluginToolSpec tool,
  required PluginPageContext pageContext,
}) async {
  final page = tool.page;
  if (page == null || page.isEmpty) return false;
  // The tab's other half of its title. It is read here, from the context this
  // function already needs for `ResponsiveHelper` and the route push, so the
  // tool handler — which may run with no localization scope — never has to
  // translate anything.
  final anchorLabel = pluginAnchorLabel(
    AppLocalizations.of(context)!,
    pageContext.messageIndex,
  );
  final key = PluginRuntimeKey.conversation(
    summary.id,
    pageContext.conversationId,
  );
  if (ResponsiveHelper.isDesktop(context)) {
    DesktopSidePanelController.instance.openPluginTab(
      PluginTab(
        pluginId: summary.id,
        instanceId: key.instanceId,
        pluginName: summary.name,
        anchorLabel: anchorLabel,
        page: page,
        params: pageContext.params,
        context: pageContext,
      ),
    );
    return true;
  }
  final ready = await provider.preparePageInstance(key, context: pageContext);
  if (!context.mounted || !ready) return false;
  // One page per key. A page that is on screen already answers this call, so
  // hand it the new call context and do not put a second host on the same
  // engine — that host could not attach (the first one owns the claim) and the
  // blocked call would sit in front of an empty page.
  if (PluginPageEngines.instance.isVisible(key)) return true;
  // Push and return: the caller may be a tool call blocked on this page, and it
  // must not be held open until the user closes the route. The page stays
  // prepared here; what finishes the call is the page's own answer.
  unawaited(
    Navigator.of(context).push<void>(
      pluginWorkspaceRoute(
        pluginId: summary.id,
        instanceKey: key,
        title: (tool.card?.title.isNotEmpty ?? false)
            ? tool.card!.title
            : summary.name,
        prepare: () => provider.preparePageInstance(key, context: pageContext),
      ),
    ),
  );
  return true;
}
