import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../l10n/app_localizations.dart';
import '../../plugins/services/plugin_pages.dart';
import '../../plugins/providers/plugin_provider.dart';
import '../../plugins/widgets/plugin_page_view.dart';
import '../models/side_panel_tab.dart';

/// One plugin page inside the desktop side panel.
///
/// The panel keeps this widget alive while it is collapsed
/// (`Visibility(maintainState: true)` + `TickerMode`), so the page is not
/// disposed on collapse — the widget is the surface that releases the runtime,
/// and `PluginPageView` is the one that places the native view in the panel's own
/// body (round U-WebView-Host A: no measured hole, no app-level overlay).
class SidePanelPluginPage extends StatefulWidget {
  const SidePanelPluginPage({super.key, required this.tab});

  final PluginTab tab;

  @override
  State<SidePanelPluginPage> createState() => _SidePanelPluginPageState();
}

class _SidePanelPluginPageState extends State<SidePanelPluginPage> {
  bool _started = false;
  bool _starting = false;
  bool _failed = false;

  PluginRuntimeKey get _key => widget.tab.runtimeKey;

  /// This surface's reference, gone; and if nobody else holds one, the page is
  /// stopped. Two calls because the failure paths can run after a collapse
  /// already released it, and a page created by an in-flight prepare after that
  /// release is exactly the orphan A11k exists to prevent.
  Future<void> _dropPage() async {
    await PluginPages.instance.release(
      _key,
      PluginPageOwner.sidePanel,
      token: widget.tab.id,
    );
    await PluginPages.instance.stopIfUnpinned(_key);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_start()));
  }

  @override
  void didUpdateWidget(SidePanelPluginPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The panel keys this widget by tab id (`ValueKey(active.id)`), so a
    // different tab is a new State, not an update here. What can arrive is a
    // newer call context for the same page (round A11g): the tab carries the
    // call being waited on *now*, and the page must answer that one. The
    // document stays — this only moves which call the page's `cuplivo.reply`
    // resolves — but it must be written here rather than relying on the push
    // that follows the open: a push to a released runtime is a no-op, and the
    // page would then answer the previous call.
    if (oldWidget.tab.id != widget.tab.id) return;
    if (identical(oldWidget.tab.context, widget.tab.context)) return;
    unawaited(
      context.read<PluginProvider?>()?.preparePageInstance(
        _key,
        context: widget.tab.context,
      ),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The panel keeps this widget (and its tab) alive while collapsed. What
    // changes is `TickerMode`: leaving the panel releases the page (round A11k),
    // and coming back is the moment to mount it again.
    final visible = TickerMode.valuesOf(context).enabled;
    if (!visible) {
      if (_started || _starting) {
        _started = false;
        _starting = false;
        unawaited(_dropPage());
      }
      return;
    }
    if (_started || _starting) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_start()));
  }

  Future<bool> _prepare() async {
    final provider = context.read<PluginProvider?>();
    if (provider == null) return false;
    return provider.preparePageInstance(_key, context: widget.tab.context);
  }

  Future<void> _start() async {
    if (!mounted || _starting || _started) return;
    _starting = true;
    // The page exists because this tab shows it. Acquire before preparing, so a
    // call that starts waiting while the document loads is not the only owner.
    await PluginPages.instance.acquire(
      _key,
      PluginPageOwner.sidePanel,
      token: widget.tab.id,
    );
    final ok = await _prepare();
    _starting = false;
    if (!mounted) {
      // The tab went away while its document loaded; a runtime created after
      // that release is the orphan round A11k exists to prevent.
      await PluginPages.instance.stopIfUnpinned(_key);
      return;
    }
    if (!ok || !TickerMode.valuesOf(context).enabled) {
      // The narrow hole the fifth device run left open: a page that cannot be
      // prepared must release its reference, which cancels the call waiting on
      // it instead of keeping the call for the user to close the tab.
      unawaited(_dropPage());
      setState(() => _failed = !ok);
      return;
    }
    setState(() {
      _started = true;
      _failed = false;
    });
  }

  @override
  void dispose() {
    unawaited(_dropPage());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    if (_started) {
      return PluginPageView(
        key: ValueKey(widget.tab.id),
        runtimeKey: _key,
        prepare: _prepare,
      );
    }
    final title = _failed ? l.pluginErrorFailed : '…';
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            Text(
              widget.tab.anchorLabel,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (_failed) ...[
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () {
                  setState(() {
                    _started = false;
                    _failed = false;
                  });
                  unawaited(_start());
                },
                child: Text(l.browserReload),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
