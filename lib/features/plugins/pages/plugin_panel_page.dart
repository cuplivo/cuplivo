import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:flutter/foundation.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_windows/webview_windows.dart' as winweb;

import '../../../core/services/plugins/plugin_catalog.dart';
import '../../../core/services/plugins/plugin_data_store.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../providers/plugin_provider.dart';

/// The plugin's own page, in an isolated WebView (round U-Panel B).
///
/// The plugin ships `ui/index.html` plus whatever it needs next to it; the host
/// only injects data. Nothing in the page can read the app's database: the
/// payload below is the plugin's own ledger, which the host appended.
class PluginPanelPage extends StatefulWidget {
  const PluginPanelPage({super.key, required this.pluginId});

  final String pluginId;

  @override
  State<PluginPanelPage> createState() => _PluginPanelPageState();
}

class _PluginPanelPageState extends State<PluginPanelPage> {
  WebViewController? _controller;
  winweb.WebviewController? _winController;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final provider = context.read<PluginProvider>();
    try {
      final entry = await provider.catalog.read(widget.pluginId);
      final manifest = entry?.manifest;
      if (manifest == null || manifest.ui.isEmpty) {
        throw StateError('plugin has no ui');
      }
      final root = provider.catalog.directory;
      final uiFile = File(p.join(root.path, widget.pluginId, manifest.ui));
      if (!await uiFile.exists()) {
        throw StateError('${manifest.ui} is missing');
      }

      final ledger = await _ledgerPayload(root.path);
      final html = _inject(await uiFile.readAsString(), ledger);

      // Windows keeps its own engine (`webview_windows`), the same one the
      // HTML preview uses; `webview_flutter` has no Windows or Linux backend.
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final controller = winweb.WebviewController();
        await controller.initialize();
        // A file path is the one way this engine takes a document from memory.
        // It goes outside the plugin folder: the document carries the
        // injected ledger, and that folder is what sync ships.
        final file = File(
          p.join(
            Directory.systemTemp.path,
            'cuplivo-plugin-${widget.pluginId}.html',
          ),
        );
        await file.writeAsString(html);
        await controller.loadUrl(Uri.file(file.path).toString());
        if (!mounted) return;
        setState(() {
          _winController = controller;
          _loading = false;
        });
        return;
      }
      if (WebViewPlatform.instance == null) {
        throw StateError('unsupported platform');
      }

      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0xFF0F1115))
        ..setNavigationDelegate(
          NavigationDelegate(
            // A plugin page renders itself; it has no business navigating
            // away, and doing so would leave the injected data behind for
            // whatever it landed on.
            onNavigationRequest: (request) =>
                request.url.startsWith('about:') ||
                    request.url.startsWith('data:') ||
                    request.url.startsWith('file:')
                ? NavigationDecision.navigate
                : NavigationDecision.prevent,
          ),
        );
      await controller.loadHtmlString(
        html,
        baseUrl: 'file://${uiFile.parent.path}/',
      );
      if (!mounted) return;
      setState(() {
        _controller = controller;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    }
  }

  /// Every day file the plugin's ledger has, as `{ "<yyyy-mm-dd>": [records] }`.
  Future<Map<String, Object?>> _ledgerPayload(String root) async {
    final store = PluginDataStore(
      root: p.join(root, widget.pluginId, PluginCatalog.dataDirName),
    );
    final payload = <String, Object?>{};
    for (final key in await store.list()) {
      if (!key.startsWith('ledger/')) continue;
      // `<day>.sum.json` is a scalar summary, not a record list; the page
      // iterates every entry, so it must not receive it.
      if (key.endsWith('.sum.json')) continue;
      final day = p.basenameWithoutExtension(key);
      payload[day] = await store.read(key);
    }
    return payload;
  }

  /// Puts the payload in front of the plugin's own document; nothing else is
  /// injected, and the page still owns its markup and styles.
  String _inject(String html, Map<String, Object?> ledger) {
    // The page may compute and draw, and may not reach the network: a plugin
    // without the `http` capability would otherwise get raw fetch() through
    // its own markup.
    const policy =
        '<meta http-equiv="Content-Security-Policy" '
        'content="default-src \'none\'; script-src \'unsafe-inline\'; '
        'style-src \'unsafe-inline\'; img-src data: file:;">';
    final script =
        '<script>'
        'window.__CUPLIVO_LEDGER__=${jsonEncode(ledger)};'
        'window.__CUPLIVO_NOW__=${DateTime.now().millisecondsSinceEpoch};'
        '</script>';
    final head = RegExp(r'<head[^>]*>', caseSensitive: false).firstMatch(html);
    if (head != null) {
      final at = head.end;
      return '${html.substring(0, at)}$policy$script${html.substring(at)}';
    }
    return '$policy$script$html';
  }

  @override
  void dispose() {
    _winController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.pluginId),
        actions: [
          IconButton(
            tooltip: l10n.pluginRetry,
            icon: const Icon(Lucide.RefreshCw, size: 20),
            onPressed: () {
              setState(() {
                _controller = null;
                _winController = null;
                _error = null;
                _loading = true;
              });
              _load();
            },
          ),
        ],
      ),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            )
          : _loading
          ? const Center(child: CircularProgressIndicator())
          : _winController != null
          ? winweb.Webview(_winController!)
          : _controller == null
          ? const SizedBox.shrink()
          : WebViewWidget(controller: _controller!),
    );
  }
}
