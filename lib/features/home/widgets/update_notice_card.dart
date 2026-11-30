import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/providers/settings_provider.dart';
import '../../../core/providers/update_provider.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/markdown/markdown_with_code_highlight.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';

/// The update notice above the conversation list.
///
/// [UpdateProvider] only supplies the pending release; this widget owns
/// whether the notice is visible, renders the changelog for the current
/// language as Markdown, and opens the platform download.
class UpdateNoticeCard extends StatelessWidget {
  const UpdateNoticeCard({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final upd = context.watch<UpdateProvider>();
    if (!settings.showAppUpdates) return const SizedBox.shrink();
    final info = upd.available;
    if (upd.checking && info == null) return const SizedBox.shrink();
    if (info == null) return const SizedBox.shrink();
    final url = info.bestDownloadUrl();
    if (url == null || url.isEmpty) return const SizedBox.shrink();

    final l10n = AppLocalizations.of(context)!;
    final title = info.build != null
        ? l10n.sideDrawerUpdateTitleWithBuild(info.version, info.build!)
        : l10n.sideDrawerUpdateTitle(info.version);
    final notes = info.notesFor(Localizations.localeOf(context));
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        color: context.appColors.surfaceCard,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => _download(context, url),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Lucide.BadgeInfo, size: 18, color: cs.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        style: TextStyle(fontWeight: AppFontWeights.emphasis),
                      ),
                    ),
                  ],
                ),
                if (notes != null && notes.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  DefaultTextStyle(
                    style: DefaultTextStyle.of(context).style.copyWith(
                      color: cs.onSurface.withValues(alpha: 0.8),
                    ),
                    child: MarkdownWithCodeHighlight(
                      text: notes,
                      baseStyle: const TextStyle(fontSize: 13, height: 1.45),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _download(BuildContext context, String url) async {
    final l10n = AppLocalizations.of(context)!;
    try {
      await launchUrl(Uri.parse(url));
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: url));
      if (!context.mounted) return;
      showAppSnackBar(
        context,
        message: l10n.sideDrawerLinkCopied,
        type: NotificationType.success,
      );
    }
  }
}
