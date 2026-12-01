import 'package:flutter/material.dart';

import '../../core/models/sidebar_layout.dart';
import '../../features/markdown_export/pages/markdown_export_page.dart';
import '../../features/settings/pages/storage_space_page.dart';
import '../../features/settings/pages/sync_settings_page.dart';
import '../../features/translate/pages/translate_page.dart';

/// The page an entry opens when it is pushed on top of the current route.
///
/// The desktop shell switches to the entry's own tab instead; the drawer has no
/// tab to switch to, so it pushes. Both read the same enum, which is the point:
/// a new entry is one value in [SidebarEntry] and one arm here.
extension SidebarEntryPages on SidebarEntry {
  void push(BuildContext context) {
    final page = switch (this) {
      SidebarEntry.translate => const TranslatePage(),
      SidebarEntry.storage => const StorageSpacePage(),
      SidebarEntry.markdownImage => const MarkdownExportPage(),
      SidebarEntry.lanSync => const SyncSettingsPage(),
      SidebarEntry.search || SidebarEntry.media || SidebarEntry.history => null,
    };
    if (page == null) return;
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }
}
