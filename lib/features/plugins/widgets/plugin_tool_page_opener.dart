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
/// One page per conversation (round A11d) and one route per page key (#1164): a
/// second call focuses the tab that is already there on desktop, and on a phone
/// it brings back the route this opener pushed — popping anything above it —
/// instead of putting a second host on one engine. Desktop puts the page in the
/// side panel; a phone pushes the page as a route.
///
/// Returns whether a page is on screen for this call, or is about to be. A
/// caller that blocks a tool call on the page must cancel when it is false: the
/// call would otherwise wait for an answer nobody can give.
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
  // One page per key from the first frame of the push. `isVisible` is not a
  // substitute: the view reports visible as soon as it builds and claims its
  // engine (`_reportVisible` in plugin_page_view.dart is gated by the claim and
  // TickerMode, not by `_presentationSettled`, which gates only the first
  // attach), so it is still false before that build — and false again while an
  // opaque route above disables TickerMode for the subtree, even though the page
  // is still on the stack. The remembered route covers both windows: it is
  // written before the push and removed when that route completes, whichever
  // way it popped (the page's close button, a system back, a pop from above, an
  // external remove).
  final pushed = _pushedRoutes[key];
  if (pushed != null && pushed.isActive) {
    // A route for this page is already on the stack. Something may sit above it
    // (a result card, a dialog); come back to the page rather than stacking.
    if (!pushed.isCurrent) {
      pushed.navigator!.popUntil((route) => identical(route, pushed));
    }
    return true;
  }
  // The route was popped and its completion callback has not run yet.
  _pushedRoutes.remove(key);
  // One page per key. A page that is on screen already has the engine, so do not
  // put a second host on it — that host could not attach (the first one owns the
  // claim) and the blocked call would sit in front of an empty page.
  // `preparePageInstance` above decides whether it takes this call's context: a
  // page that is still waiting on an answer keeps the call it was opened for
  // rather than being rebound to this one.
  if (PluginPageEngines.instance.isVisible(key)) return true;
  final route = pluginWorkspaceRoute(
    pluginId: summary.id,
    instanceKey: key,
    title: (tool.card?.title.isNotEmpty ?? false)
        ? tool.card!.title
        : summary.name,
    prepare: () => provider.preparePageInstance(key, context: pageContext),
  );
  _pushedRoutes[key] = route;
  // Push and return: the caller may be a tool call blocked on this page, and it
  // must not be held open until the user closes the route. The page stays
  // prepared here; what finishes the call is the page's own answer.
  unawaited(
    Navigator.of(context).push<void>(route).whenComplete(() {
      // Only this route's own completion may forget the entry: a later push for
      // the same key has already replaced it.
      if (identical(_pushedRoutes[key], route)) _pushedRoutes.remove(key);
    }),
  );
  return true;
}

/// The route this opener pushed for each page key, while it is still installed.
///
/// Process-wide like the engines it guards: the opener is a function called from
/// the tool loop and the result card, and neither has a widget that could own
/// the state. Tests reset it so one case cannot inherit a route handle.
final _pushedRoutes = <PluginRuntimeKey, Route<void>>{};

/// Forgets every remembered route.
///
/// Production forgets an entry exactly when its route completes; this is the
/// test hook for a case that ends with a route still pushed.
@visibleForTesting
void debugResetPluginToolPageRoutes() => _pushedRoutes.clear();

/// Whether [key] has a remembered route. Test hook only.
@visibleForTesting
bool debugHasPluginToolPageRoute(PluginRuntimeKey key) =>
    _pushedRoutes.containsKey(key);
