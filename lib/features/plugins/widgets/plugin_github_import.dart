import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';

import '../../../core/services/github/github_source.dart';
import '../../../core/services/plugins/plugin_directory_sync.dart';
import '../../../core/services/plugins/plugin_import.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../settings/widgets/custom_theme_widgets.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/format_bytes.dart';
import '../../../shared/widgets/animated_progress_bar.dart';
import '../../../shared/widgets/form_sheet.dart';
import '../../../shared/widgets/ios_form_text_field.dart';
import '../../../shared/widgets/section_card.dart';
import '../providers/plugin_provider.dart';
import 'plugin_import_messages.dart';

/// Downloads a plugin from a GitHub repository and unpacks it into staging.
///
/// Returns the manifest and the folder it was unpacked into; the caller owns
/// that folder (and its cleanup) and runs the same consent/update ladder every
/// other source goes through. Null means the user cancelled or the download
/// was refused before anything landed.
///
/// Failures stay in the sheet: "repository not found" and "network is down" are
/// different mistakes, and the user can fix the link or retry without opening
/// the sheet again.
Future<({PluginManifest manifest, Directory staging})?> showPluginGitHubImport(
  BuildContext context,
) {
  if (_isDesktop) {
    return showAppDialog<({PluginManifest manifest, Directory staging})>(
      context,
      maxWidth: 460,
      child: const PluginGitHubImportForm(),
    );
  }
  return showFormSheet<({PluginManifest manifest, Directory staging})>(
    context,
    builder: (_) => const PluginGitHubImportForm(),
  );
}

bool get _isDesktop =>
    defaultTargetPlatform == TargetPlatform.macOS ||
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.linux;

class PluginGitHubImportForm extends StatefulWidget {
  const PluginGitHubImportForm({super.key});

  @override
  State<PluginGitHubImportForm> createState() => _PluginGitHubImportFormState();
}

class _PluginGitHubImportFormState extends State<PluginGitHubImportForm> {
  final TextEditingController _controller = TextEditingController();
  final ValueNotifier<GitHubDownloadProgress?> _progress =
      ValueNotifier<GitHubDownloadProgress?>(null);
  Completer<void>? _cancel;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _controller.dispose();
    _progress.dispose();
    super.dispose();
  }

  void _cancelAndClose() {
    final cancel = _cancel;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    Navigator.of(context).maybePop();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context)!;
    final ref = GitHubRef.tryParse(_controller.text);
    if (ref == null) {
      setState(() => _error = l10n.pluginImportGitHubInvalid);
      return;
    }

    FocusScope.of(context).unfocus();
    final provider = context.read<PluginProvider>();
    final cancel = Completer<void>();
    setState(() {
      _busy = true;
      _error = null;
      _progress.value = null;
    });
    _cancel = cancel;

    Directory? staging;
    var handedOff = false;
    try {
      staging = await provider.createImportStaging();
      final bytes = await downloadGitHubZip(
        ref,
        maxBytes: PluginDirectorySync.maxZipBytes,
        cancelSignal: cancel.future,
        onProgress: (progress) => _progress.value = progress,
      );
      final manifest = await readPluginImportZipBytes(
        bytes,
        staging,
        subdir: ref.subdir,
      );
      handedOff = true;
      if (!mounted) return;
      Navigator.of(context).pop((manifest: manifest, staging: staging));
    } on http.RequestAbortedException {
      // The user cancelled or closed the sheet; nothing to report.
      if (mounted) setState(() => _busy = false);
    } on GitHubSourceException catch (failure) {
      _showError(gitHubFailureMessage(l10n, failure));
    } on PluginImportException catch (failure) {
      _showError(importFailureMessage(l10n, failure));
    } on FormatException {
      // The downloader's only FormatException is its size cap.
      _showError(l10n.pluginImportZipTooLarge);
    } on SocketException {
      _showError(l10n.pluginImportGitHubNetwork);
    } on http.ClientException {
      _showError(l10n.pluginImportGitHubNetwork);
    } on HttpException {
      _showError(l10n.pluginImportGitHubNetwork);
    } catch (error) {
      _showError(l10n.pluginImportFailed('$error'));
    } finally {
      _cancel = null;
      if (!handedOff && staging != null) {
        try {
          await staging.delete(recursive: true);
        } catch (error) {
          debugPrint('plugin import: staging kept: $error');
        }
      }
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final fields = SectionCard(
      children: [
        IosFormTextField(
          label: l10n.pluginImportGitHubLabel,
          controller: _controller,
          hintText: l10n.pluginImportGitHubHint,
          inlineLabel: false,
          autofocus: true,
          enabled: !_busy,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          onSubmitted: (_) {
            if (!_busy) _submit();
          },
        ),
        ValueListenableBuilder<GitHubDownloadProgress?>(
          valueListenable: _progress,
          builder: (context, progress, _) => progress == null
              ? const SizedBox.shrink()
              : _DownloadProgress(
                  progress: progress,
                  label: l10n.pluginImportDownloading,
                ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: Text(
              _error!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 13,
                height: 1.35,
              ),
            ),
          ),
      ],
    );
    final actions = FormSheetActions(
      cancelLabel: l10n.pluginCancel,
      confirmLabel: l10n.pluginImportAction,
      onCancel: _cancelAndClose,
      onConfirm: _busy ? null : _submit,
      busy: _busy,
    );

    if (_isDesktop) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppDialogHeader(title: l10n.pluginImportGitHubTitle),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.6,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: fields,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: actions,
          ),
        ],
      );
    }

    return FormSheet(
      title: l10n.pluginImportGitHubTitle,
      actions: actions,
      children: [fields],
    );
  }
}

class _DownloadProgress extends StatelessWidget {
  const _DownloadProgress({required this.progress, required this.label});

  final GitHubDownloadProgress progress;
  final String label;

  @override
  Widget build(BuildContext context) {
    final fraction = progress.fraction;
    final total = progress.totalBytes;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(label, style: const TextStyle(fontSize: 13)),
              ),
              if (fraction != null)
                Text(
                  '${(fraction * 100).floor()}%',
                  style: const TextStyle(fontSize: 13),
                ),
            ],
          ),
          const SizedBox(height: 8),
          AnimatedProgressBar(fraction: fraction),
          if (total != null) ...[
            const SizedBox(height: 6),
            Text(
              '${formatBytes(progress.receivedBytes)} / ${formatBytes(total)}',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
