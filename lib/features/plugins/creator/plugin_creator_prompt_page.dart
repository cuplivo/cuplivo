import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/settings_provider.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../theme/app_font_weights.dart';
import '../../settings/widgets/custom_theme_widgets.dart';
import 'plugin_creator_prompt.dart';

/// Opens the editable creator prompt: a dialog on desktop, a page on mobile.
/// The entry sits under the assistant's plugin-creator switch, like Memory's
/// prompt rows.
Future<void> showPluginCreatorPromptEditor(BuildContext context) async {
  const desktopPlatforms = {
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  };
  if (desktopPlatforms.contains(defaultTargetPlatform)) {
    await showAppDialog<void>(
      context,
      maxWidth: 560,
      child: Builder(
        builder: (dialogContext) => SizedBox(
          height: 520,
          child: PluginCreatorPromptEditor(
            desktopDialog: true,
            onClose: () =>
                Navigator.of(dialogContext, rootNavigator: true).maybePop(),
          ),
        ),
      ),
    );
    return;
  }
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (routeContext) => PluginCreatorPromptEditor(
        onClose: () => Navigator.of(routeContext).maybePop(),
      ),
    ),
  );
}

class PluginCreatorPromptEditor extends StatefulWidget {
  const PluginCreatorPromptEditor({
    super.key,
    required this.onClose,
    this.desktopDialog = false,
  });

  final VoidCallback onClose;
  final bool desktopDialog;

  @override
  State<PluginCreatorPromptEditor> createState() =>
      _PluginCreatorPromptEditorState();
}

class _PluginCreatorPromptEditorState extends State<PluginCreatorPromptEditor> {
  final _controller = TextEditingController();
  bool _hydrated = false;
  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_hydrated) return;
    _hydrated = true;
    _controller.text = resolvedPluginCreatorPrompt(
      context.read<SettingsProvider>(),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    setState(() => _busy = true);
    await context.read<SettingsProvider>().setPluginCreatorPrompt(
      _controller.text,
    );
    if (!mounted) return;
    widget.onClose();
  }

  Future<void> _reset() async {
    if (_busy) return;
    setState(() => _busy = true);
    await context.read<SettingsProvider>().resetPluginCreatorPrompt();
    if (!mounted) return;
    _controller.text = defaultPluginCreatorPrompt;
    setState(() => _busy = false);
  }

  Widget _body(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 48,
          child: Row(
            children: [
              Expanded(
                child: Text(
                  l10n.pluginCreatorPromptNavTitle,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: AppFontWeights.semibold,
                  ),
                ),
              ),
              IconButton(
                tooltip: l10n.pluginCreatorPromptReset,
                onPressed: _busy ? null : _reset,
                icon: const Icon(Lucide.RotateCcw, size: 18),
              ),
              IconButton(
                tooltip: l10n.pluginCreatorPromptSave,
                onPressed: _busy ? null : _save,
                icon: Icon(
                  Lucide.Check,
                  size: 19,
                  color: theme.colorScheme.primary,
                ),
              ),
              if (widget.desktopDialog)
                IconButton(
                  tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                  onPressed: widget.onClose,
                  icon: const Icon(Lucide.X, size: 18),
                ),
            ],
          ),
        ),
        Divider(
          height: 1,
          thickness: 0.5,
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.16),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: TextField(
            controller: _controller,
            expands: true,
            maxLines: null,
            textAlignVertical: TextAlignVertical.top,
            style: const TextStyle(
              fontSize: 12,
              height: 1.5,
              fontFamily: 'monospace',
            ),
            decoration: InputDecoration(
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              contentPadding: const EdgeInsets.all(12),
              filled: true,
              fillColor: theme.colorScheme.surfaceContainerLowest,
            ),
          ),
        ),
        const SizedBox(height: 10),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: _body(context),
    );
    if (widget.desktopDialog) return content;
    return Scaffold(
      appBar: AppBar(
        title: Text(AppLocalizations.of(context)!.pluginCreatorPromptNavTitle),
      ),
      body: SafeArea(child: content),
    );
  }
}
