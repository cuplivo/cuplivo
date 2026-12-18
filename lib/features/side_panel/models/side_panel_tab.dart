import 'dart:io';
import 'dart:ui' show VoidCallback;

import '../../../core/services/browser/browser_service.dart';
import '../../../core/models/workspace_file_owner.dart';
import '../../../core/services/plugins/plugin_page_context.dart';
import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../workspace/widgets/preview/workspace_text_editing.dart';
import '../../browser/models/browser_models.dart';

enum SidePanelTabKind { topics, files, web, preview, subagent, plugin }

sealed class SidePanelTab {
  const SidePanelTab();
  String get id;
  SidePanelTabKind get kind;
  bool get pinned => false;
  bool get closable => !pinned;
  Map<String, Object?> toJson();
}

class PinnedTab extends SidePanelTab {
  const PinnedTab(this.kind)
    : assert(kind == SidePanelTabKind.topics || kind == SidePanelTabKind.files);
  @override
  final SidePanelTabKind kind;
  @override
  String get id => kind.name;
  @override
  bool get pinned => true;
  @override
  Map<String, Object?> toJson() => {'kind': kind.name, 'id': id};
}

class WebTab extends SidePanelTab {
  const WebTab({required this.browserTabId, required this.browser});
  final String browserTabId;
  final BrowserService browser;
  BrowserTab? get page =>
      browser.tabs.where((tab) => tab.id == browserTabId).firstOrNull;
  String? get conversationId => page?.ownerSessionId;
  bool get evicted =>
      page != null &&
      (page!.url != 'about:blank' || page!.hasContent) &&
      !browser.hasLiveEngine(browserTabId);
  @override
  String get id => 'web:$browserTabId';
  @override
  SidePanelTabKind get kind => SidePanelTabKind.web;
  @override
  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'id': id,
    'browserTabId': browserTabId,
    'conversationId': conversationId,
    'title': page?.title,
    'url': page?.url,
  };
}

class PluginTab extends SidePanelTab {
  const PluginTab({
    required this.pluginId,
    required this.instanceId,
    required this.pluginName,
    required this.anchorLabel,
    required this.page,
    this.params = const <String, Object?>{},
    this.context,
  });

  final String pluginId;
  final String instanceId;
  final String pluginName;
  final String anchorLabel;
  final String page;
  final Map<String, Object?> params;
  final PluginPageContext? context;

  PluginRuntimeKey get runtimeKey =>
      PluginRuntimeKey(pluginId: pluginId, instanceId: instanceId);

  @override
  String get id => runtimeKey.id;

  @override
  SidePanelTabKind get kind => SidePanelTabKind.plugin;

  @override
  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'id': id,
    'pluginId': pluginId,
    'instanceId': instanceId,
    'pluginName': pluginName,
    'anchorLabel': anchorLabel,
    'page': page,
    'params': params,
    if (context != null) 'context': context!.toJson(),
  };
}

class PreviewTab extends SidePanelTab {
  PreviewTab({
    required this.id,
    required String path,
    required this.source,
    this.owner,
    bool startEditing = false,
    VoidCallback? onPathChanged,
  }) : _path = path,
       editing = owner == null
           ? null
           : (WorkspaceTextEditing(
               File(path),
               owner,
               onPathChanged: onPathChanged,
             )..startEditingOnOpen = startEditing);
  @override
  final String id;
  final String _path;
  String get path => editing?.file.path ?? _path;
  final WorkspaceFileOwner? owner;
  final WorkspaceTextEditing? editing;
  final String source;
  @override
  SidePanelTabKind get kind => SidePanelTabKind.preview;
  @override
  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'id': id,
    'path': path,
    'source': source,
    if (owner case final scope?)
      'owner': {'kind': scope.kind.name, 'id': scope.id},
  };
}

class SubagentTab extends SidePanelTab {
  const SubagentTab(this.childId, this.title, {this.temporary = false});
  final bool temporary;
  final String childId, title;
  @override
  String get id => 'subagent:$childId';
  @override
  SidePanelTabKind get kind => SidePanelTabKind.subagent;
  @override
  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'child': childId,
    'title': title,
  };
}
