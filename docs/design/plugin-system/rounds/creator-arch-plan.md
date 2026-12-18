# A｜路径统一：施工计划

> 目标：把插件树落成 `WorkspacePaths` 的一个路径区，创作与改插件都走已有的文件工具；不新建一套文件实现。
> 依据：[creator-arch-facts.md](creator-arch-facts.md)（分支 `feat/plugin` @ `7951058a9`）。本文件只定步骤，不含实现。

## 四问

### 1. 没有绑工作区时，A 还成立吗？

**成立**：创作开关打开时，用`WorkspaceToolContext.pluginsOnly` 这个新落点把**同一套** `WorkspaceToolsService` / `HostFileTools` 挂出来，cwd = `/plugins`，不需要绑工作区，也不复制文件实现。

- 回落顺序改为：已绑工作区的 `WorkspaceToolsService.resolve()` → 未绑且 `LocalToolsService.pluginCreatorEnabled(assistant)` → `pluginsOnly` → 都没有 → `skillsOnly`（`lib/features/home/services/message_generation_service.dart:346-349`）。
- `pluginsOnly` 是 `skillsOnly` 的兄弟：占位 `Workspace`、空 `WorkspaceBinding`（`cwd` 设为 `/plugins`）、真实 session 目录、真实 `pluginsHostDir`；`workspaceId` 传 null，`_markToolsUsed` 跳过（`workspace_tool_context.dart:26-57` 已给出占位写法）。它固定用 sandboxed 路径，所有平台模型看到的都是 `/plugins`，桌面上也不会把宿主绝对路径塞进提示词。
- 工具开关要像 `skillsOnly` 一样绕过 workspace 级设置：`_enabled`/`ToolCallPermission.isEnabled`/`WorkspaceToolsService.handle` 三处都要认 `ctx.pluginsOnly`；否则 `ToolHandlerService` 的 `isToolEnabled` 回调会对占位 id 返回 false（`tool_handler_service.dart:93-94`）。
- `buildToolDefinitions` 只给文件工具（`read_file`、`write_file`、`edit_file`、`list_dir`、`glob`、`grep`，按图像能力再加 `view_image`），不给 `shell`；`buildPromptFragment` 给一个只描述 `/plugins` 的 `<workspace>` 块。
- 已绑工作区 + 创作开关时，`resolve(includePlugins: true)` 把同一个 plugins zone 加进已有上下文；开关关闭的普通对话完全看不到 `/plugins`。

### 2. `/plugins` 区怎么进 `WorkspacePaths`

- 新 zone `WorkspaceZone.plugins`；guest 根 `/plugins`，host 根 `<appData>/plugins`（`AppDirectories.getPluginsDirectory()`）。`WorkspacePaths` 两个构造器加**可选** `pluginsHostDir`；为空时不产生 `/plugins`，现有调用点零改动（`workspace_paths.dart:33-56`）。
- 映射：`_mapGuest`、`toModelPath`、`_classifyHost`、`_hostInsideZone` 各加一个 plugins 分支；`isWritableZone(plugins)` 为 true。`linkFor` 返回 `kelivo://plugins/<rel>`，`KelivoLinkKind.pluginFile` 让 `FileLinkResolver` 直接解析 `<appData>/plugins`（无工作区绑定时也能预览），文件芯片不再是“无法预览”。
- `mounts` **不加入** plugins：文件工具用得到，shell/VM 拿不到；sandboxed 平台因此无法用 shell 绕过“已装代码要批准”。桌面 native shell 本来就能看整个文件系统且每次都要 shell 批准，本轮不把它算进保证。
- 草稿：`/plugins/.drafts/<draftId>/`，`draftId` 仍是 `d-xxxxxxxx`；`PluginDrafts.root` 从 `<appData>/plugin-drafts` 改为 `<appData>/plugins/.drafts`，删掉 `AppDirectories.getPluginDraftsDirectory`（`app_directories.dart:160-166`）。
- 扫描器无需新增排除，但要用测试锁住：`PluginCatalog.scan` 已跳过点开头目录（`plugin_catalog.dart:54`）；`PluginDirectorySync.exportZip` 只导出 per-id 目录（`plugin_directory_sync.dart:43-78`）；备份白名单没有 `plugins`（`data_sync.dart:313-329`）；`PluginDirectorySync.sweep` 只删 `.sync-*`。
- 安装时要跳过草稿的 `.draft.json`，否则它会随插件一起装进 `<id>/`（`PluginCatalog.install` 的复制循环加一个跳过；`codeHashOf` 与 `_travels` 不替它兜底）。

### 3. 批准在哪一处扩展

只在 `WorkspaceFileAccess.resolve` 的两处 `authorize`（`workspace_file_access.dart:64-69,83-88`）加同一个判据：

```dart
bool needsApproval(ResolvedPath r, {required bool write}) {
  if (r.zone == WorkspaceZone.outside) return true;       // 原规则，原样保留
  if (!write || r.zone != WorkspaceZone.plugins) return false;
  final rel = WorkspacePaths.relativeToHostRoot(paths.pluginsHostDir!, r.hostPath);
  return rel == null || !(rel == '.drafts' || rel.startsWith('.drafts/'));
}
```

- 草稿读写都免批准；已装 `<id>/` 的**读**免批准（`read_file`、`list_dir`、`glob`、`grep`），**写**（`write_file`、`edit_file`）必批准，且 full-access 不豁免：`requireOwnApproval` 让 `ToolCallPermission.authorize` 跳过 full-access 早退，`byFullAccess` 当作“没回答”重问，三次后拒绝——与 `plugin_install` 同一形状。判据里的 `write` 就是 `resolve(..., write: true)` 带来的，不需要新参数。
- install 仍走 `plugin_install` 自己的卡片，不进这条。
- `_checkZones` 再加一条写拒绝：`/plugins` 下除 `.drafts/<合法 draftId>/…` 与已装 `<id>/…` 之外的写（`.trash`、`.superseded`、`.sync-*`、`plugins` 根文件）一律 `path_outside`；与 skills 的 `.bundled-` 保留前缀同一形状。
- 不误伤 outside：新判据只是 OR 的一项；outside 仍由原 `needed` 分支触发，sandboxed 的 `path_outside` 拒绝在 `_checkZones`（`:100-105`）完全没动。测试矩阵：native outside 仍问、sandbox outside 仍拒、workspace 读写不问、草稿读写不问、已装读不问、已装写必问（含 full access）。
- 判草稿要用解析后的 host 相对路径（`relativeToHostRoot`），不能用模型字符串，避免 `..`/符号链接绕过。

### 4. 重载

- **install 后**：`PluginProvider._afterInstall(id)` 在 `catalog.install` 之后、`refresh()` 之前调 `await _client?.stop(id)`（并移除该插件主题提交）。不做原地重载；下一次 slot render / 打开面板 acquire 时由 `_create` 重新读 manifest 与文件（`plugin_web_client.dart:237-277`）。没有“热重载”。
- **改已装插件后**：文件工具写成功后**不自动 stop**（模型可能连续改多个文件，中途停运行时会让页面丢失内存状态）；只通过新增的 `WorkspaceToolsService.onPluginCodeChanged(id)` 通知 `PluginProvider` 标“已改过”，由用户点“重载”触发 `reloadCode(id)` = `stop` + 清主题 + `refresh`。A 稿里的“重载”就是这个动作。
- “已改过”不要新造状态：把 `refresh()` 里 `modified: update != null && ...` 的 `update != null` 条件去掉（`plugin_provider.dart:393-397`），每个已装插件在一次 refresh 里算一次 `isModified`；列表/详情页按 `summary.modified` 显示“已改过 / 重载”。
- 面板已经打开时，stop 会丢掉当前文档；重载后需关闭重开（或由页面自己重建），本轮不把它包装成“无感热重载”。
- 同步落地的文件改动没有 provider 钩子（`SyncDataPlane.applyPluginBlob`），本轮不覆盖；按现有“下次 stop/evict 才生效”记录在案。

## 工具与提示词

- 最终三个工具：`plugin_new`、`plugin_try`、`plugin_install`；`plugin_write` 删除；`plugin_read` 本来就不存在。
- `plugin_new` 返回值里的路径改成实际的 `<modelPluginsDir>/.drafts/<draftId>`：`ToolHandlerService` 已有 `workspaceContext`，创建 `PluginCreatorService` 时把 `ctx.paths.modelPluginsDir` 传进去即可（`tool_handler_service.dart:787`）；不再拼 `plugin-drafts/...`。
- `plugin_try` 的 `readFile` 从固定 4 文件白名单改成“draft 根内任意相对路径”（含 containment 检查）；manifest 的 entry/ui 由它自己决定。
- `plugin.json` 不再在每次写时校验：`write_file` 写原样，`plugin_try` 与 `plugin_install` 负责报错。`PluginDrafts.write`、`allowedPaths`、64 KB/256 KB/6 文件上限一起删除（它们是封闭子集的产物）。
- 提示词改这几处（`plugin_creator_prompt.dart`）：`19-21` 的 workflow 改为 `plugin_new -> read_file/write_file/edit_file -> plugin_try -> plugin_install`；删掉“Only plugin_install asks the user”，改成“安装与写已装插件代码会问；读已装代码不问”；`30` 的 try 限制保留；新增一句“草稿在 `/plugins/.drafts/<draftId>`，已装代码在 `/plugins/<id>`，写已装代码会弹卡”。
- UI：`chat_message_widget.dart:590-593,643-646` 删除 write 的图标/文案分支；`pluginCreatorWrite` 从 7 个 ARB 删除并 `flutter gen-l10n`；`plugin_creator_tools_test` 的“四个工具”改成“三个”。
- 新增 l10n：`pluginCodeChanged`、`pluginReload`（英文 + 其余 6 个 locale），同样走 gen-l10n 与 `translate.py check`。

## 分步提交

### Commit 1｜Step 1 + 2：草稿迁移 + `plugins` zone（一个提交）

- 改（草稿）：`app_directories.dart`（删 `getPluginDraftsDirectory`）、`plugin_provider.dart:174-184`（root = `<plugins>/.drafts`）、`plugin_drafts.dart` 文档与根假设。
- 改（zone）：`workspace_runtime.dart:6`、`workspace_paths.dart`（可选参数、`guestPlugins`、`modelPluginsDir`、映射、分类、`toModelPath`、`isWritableZone`、`mounts` 不含它）、`workspace_tools_service.dart` 的 `linkFor`/`_pathVocab`。
- 验收：`PluginDrafts` 的既有测试 + 新断言“草稿在 `.drafts` 下、`PluginCatalog.scan()` 看不到它、`refresh()` 不列它”；新测试 `workspace_paths_plugins_test.dart`：有根时 `/plugins/<id>/main.js` → host `<plugins>/<id>/main.js`、zone plugins；无根时 `/plugins` 抛 `PathResolutionException`；`/workspace` 解析不变；`mounts` 里没有 plugins。
- 已有测试：`plugin_drafts_test` 用注入 root，预期不改；`plugin_creator_install_test` 若断言 `plugin-drafts/` 字符串需更新；`workspace_paths_test` 的精确 `mounts` 列表在无根时不变，其余构造点因参数可选零改动。

### Commit 2｜Step 3：未绑工作区的创作上下文 + 批准判据（单独提交）

- 改：`workspace_tool_context.dart`（`pluginsOnly` 工厂/字段）、`workspace_tools_service.dart`（`_enabled` 旁路、定义过滤、prompt 分支、`_markToolsUsed`、`workspaceId`、`linkFor`）、`workspace_file_access.dart`（`needsApproval` + `requireOwnApproval` + 保留路径拒绝 + 只允许 `/plugins`）、`conversation_tool_permissions.dart`（full-access 不豁免的 own-approval 循环）、`file_link_resolver.dart`（`pluginFile` 链接/解析）、`plugin_drafts.dart`（draft 路径判定）、`plugin_catalog.dart`（安装跳过 `.draft.json`）、`message_generation_service.dart`（回落顺序 + 已绑时 `includePlugins`）、`tool_handler_service.dart`（`_workspaceTools` 接线 + 把 `modelPluginsDir` 传给 `PluginCreatorService`）、`plugin_creator_service.dart`（`plugin_new` 返回模型路径）。
- 验收：新 `plugin_creator_unbound_test.dart`：无 workspace、开关开 → 定义含 `read_file`/`write_file`/`edit_file`/`glob`、不含 `shell`；`write_file` 写 `/plugins/.drafts/d-…/main.js` 成功且 `DenyApproval.calls == 0`；**读** `/plugins/<id>/main.js` 成功且 `calls == 0`；**写**它 `approval_denied`、`calls == 1` 且文件未变；`/chat` 等 `/plugins` 之外的路径被拒；开关关 → 无 `/plugins`。`workspace_permissions_test` 追加上述矩阵。
- 已有测试：`skills_only_context_test` 不变；`workspace_tools_service_test` 可能因新增 branch 需要补 fake；这是最容易碰 wiring 的一步。

### Commit 3｜Step 4：删 `plugin_write` + full-access 也拦已装写（本次一起提交）

- 改：`plugin_creator_tools.dart`（三工具/删 write schema）、`plugin_creator_service.dart`（删 `_write`/`next`）、`plugin_creator_prompt.dart`（三工具 + `/plugins` 路径 + 读免写问）、`plugin_drafts.dart`（删 `write`/`allowedPaths`/尺寸与文件数上限，`readFile` 改 containment）、`plugin_catalog.dart`（安装跳过 `.draft.json`）、`chat_message_widget.dart`、7 个 ARB + 生成文件、`plugin_creator_tools_test`、`plugin_creator_install_test`、`plugin_drafts_test`。
- 验收：`LocalToolsService.buildToolDefinitions` 对开关键返回 3 个 schema；prompt 不再含 `plugin_write`，含“读已装代码不问，写要问”与两个路径；full-access 下写草稿 `calls == 0`、写已装代码仍 `calls == 1`/`approval_denied`；blanket byFullAccess 连弹三次后拒绝；“Never use”预算仍 < 4000 字符；`flutter gen-l10n` 重生成一致。
- 已有测试：`plugin_creator_tools_test` 的 4→3、prompt 断言；`plugin_creator_install_test` 改用 `File.writeAsString`；`plugin_drafts_test` 删除 write/cap 用例、保留 create/scan/install 路径。

### Commit 4｜Step 5：install 停运行时，改代码后显式重载

- 改：`plugin_provider.dart`（`_afterInstall` 里 stop + 清主题；去掉 `modified` 的 update 条件；新增 `reloadCode(id)`）、`workspace_tools_service.dart`（写成功后回调 `onPluginCodeChanged`）、`tool_handler_service.dart:78-95`（把回调接到 `PluginProvider`）、`plugin_list_view.dart`/`plugin_detail_page.dart`（`modified` 时显示“重载”）、ARB。
- 验收：用 fake client/pool 断言 install 后 `stop` 被调一次；`edit_file` 写已装 `main.js` 后 `stop` **未**被调而 `isModified` 为 true；点 `reloadCode` 后 `stop` 被调、下一次 `render` 读到新内容（fake runtime 记录 load 次数）；安装后旧主题不再生效。
- 已有测试：`plugin_provider_asset_bytes_test` 等 provider 测试需注入 fake client；`plugin_creator_install_test` 断言 install 后的 stop；`plugin_web_client_test` 不需改。

### Commit 5｜Step 6：端到端锁住 A，补文档

- 改：新 `test/features/plugins/plugin_creator_path_region_test.dart`（无 workspace 全流程：`plugin_new` → `write_file` 写 `plugin.json`/`main.js` → `plugin_try` → `plugin_install` → `edit_file` 改已装代码（批准）→ `reloadCode` → 新 render）；`docs/design/plugin-system/creator-mode.md`、`creator-tools.md` 改成三工具与 `/plugins` 路径；round 记录补一句“A 已选”。
- 验收：`dart analyze --fatal-infos lib test`；`dart format`；`flutter test test/features/plugins test/core/services/workspace test/core/services/plugins`；本地化 gate。不跑全量 `flutter build`。
- 已有测试：预计只改本轮涉及的 creator/workspace/provider 测试；全量套件由 Leader/CI 跑。

## 最可能翻车的一步

**Step 3**：`pluginsOnly` 要让同一套工具在没有 `Workspace` 行的情况下通过三处 workspace 级开关（定义、`isEnabled`、handler），同时 approval 判据又必须使用真实 `pluginsHostDir`；一处漏掉就会表现成“工具列表有、调用报 tool_disabled”，或者占位 workspace 的 `workspaceId` 让 `ToolCallPermission` 判成 `context_changed`。
