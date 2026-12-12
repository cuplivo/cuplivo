# 创作者工作区的五项事实

> 分支 `feat/plugin`，tip `7951058a9`。只读核查，不含实现；行号以该 tip 为准。
> 目的：为 A（路径统一）/ B（工作区统一）两份 round 稿提供可核对的事实底盘。

## 一句话结论

| # | 问题 | 结论 |
|---|------|------|
| 1 | `/skills` 先例 | `/skills` 是 `WorkspacePaths` 的完整路径区（`WorkspaceZone.skills`），正常上下文里可读也可写；只有"没绑工作区"的 `skillsOnly` 上下文把它收窄成只读，且只暴露 `read_file`。 |
| 2 | 批准模型 | 一次文件调用要不要问，只由 `resolved.zone == WorkspaceZone.outside` 决定；不存在按路径前缀的批准规则，但"问不问"只有一个咽喉点，且已有按前缀做写拒绝的先例（skills 的 `.bundled-`）。 |
| 3 | 同步/备份排除 | 现成先例有三套：工作区同步按目录名在任意深度剪枝；备份只拷白名单根并对 `sessions/<id>/tmp` 单独剪枝；插件同步按单个 `<id>` 目录导出，并用 `_travels` 排除 `.superseded/`、`.install.json`、`.sync-*`。 |
| 4 | 运行时重载 | 只有"丢掉运行时"的入口（`PluginRuntimePool.release` / `PluginWebClient.stop`），没有原地重载；一个运行时的文档只加载一次，下次 acquire 才重读文件。`.install.json` 不标记"被改过"，`isModified` 每次现算哈希；`PluginProvider.refresh` 只重扫列表，不碰运行时。 |
| 5 | 安装动作 | 工具层与 catalog 层已经分工：`plugin_install` 做会话归属、能力批准、源清理；`PluginCatalog.install` 做校验、staging、换入、`.trash`、`.install.json`。真正剩下的"安装"是"复制换入"而不是"移进目录"，且当前不含重载。 |

## 1. `/skills` 先例

**结论**：`/skills` 不是只读特例，而是一个与 workspace/chat/tmp 同级的 zone；它的只读性来自 `skillsOnly` 上下文的工具裁剪与 zone 限制，不来自 `WorkspacePaths` 本身。

**在 `WorkspacePaths` 里怎么表达**

- `WorkspaceZone` 共六种：`workspace`、`chat`、`skills`、`tmp`、`external`、`outside`（`lib/core/services/workspace/workspace_runtime.dart:6`）。
- sandboxed 的 guest 根是 `/workspace`、`/chat`、`/skills`、`/tmp`（`lib/core/services/workspace/workspace_paths.dart:77-80`）；external 挂载另有 `/mounts/<name>`（`lib/core/models/external_mount.dart:12,18`）。native 没有 guest 根，直接用 `workspaceHostRoot` / `sessionHostDir` / `skillsHostDir` / `tmpHostRoot`（`workspace_paths.dart:82-86`）。
- `/skills` 有自己的 host 根、guest 根和 mount（`workspace_paths.dart:88-97`），解析优先级排在 external、workspace、chat 之后、tmp 之前（`workspace_paths.dart:254-298`）。
- 宿主路径归类时，skills 排在最前，即使 workspace 根覆盖它也会被认成 skills（`workspace_paths.dart:300-312`）。

**它只读吗**

- 正常上下文：不是。`isWritableZone(skills)` 返回 `true`（`workspace_paths.dart:99-110`），prompt 也明确说"shared skill library (writable). Use write_file to install skills"（`lib/core/services/workspace/workspace_tools_service.dart:426-430`）。注意 `isWritableZone` 目前没有任何调用者——真正的写许可来自工具开关与下面这些按路径的拒绝。
- 技能区内唯一的写拒绝是保留前缀：相对路径以 `.bundled-` 开头时拒绝（`lib/core/services/workspace/workspace_file_access.dart:114-131`，常量在 `lib/core/services/skills/skill.dart:4`）。
- `skillsOnly` 上下文：只读。`WorkspaceToolContext.skillsOnly` 用一个占位 workspace 和只含 skills 的 sandbox 路径（`lib/core/services/workspace/workspace_tool_context.dart:26-57`）；工具定义只有 `read_file`（`workspace_tools_service.dart:194-220`），执行时非 `read_file` 一律 `skills_only` 错误（`workspace_tools_service.dart:548-554`），访问层再要求 zone 必须是 skills（`workspace_file_access.dart:93-99`，并在 `workspace_tools_service.dart:1086-1092` 再查一次）。

**谁挂的**

- 所有已绑工作区的文件工具：`WorkspaceToolsService.resolve` 取 `AppDirectories.getSkillsDirectory()`，sandboxed/native 两种 `WorkspacePaths` 都把 `skillsHostDir` 传进去（`workspace_tools_service.dart:163-177`）。
- 未绑工作区时的 skills-only 回退：`message_generation_service` 在 `WorkspaceToolsService.resolve` 返回 null 后调用 `_skillsOnlyContext`（`lib/features/home/services/message_generation_service.dart:346-349`），后者只在 assistant/会话确实选了 skill 时才建上下文（`message_generation_service.dart:1533-1556`）。
- 浏览器自动保存/读取用的同一套权限：`main.dart:259-264`。
- 终端：`lib/features/workspace/terminal/open_terminal.dart:125-131`。

## 2. 批准模型

**结论**：批准不是按路径前缀算的，而是按"解析后的 zone 是否 outside"算的；路径前缀只用来决定 zone（以及少数写拒绝），所以"某前缀免批准、另一前缀必批准"需要新策略，不能只加一个 zone。

**现在怎么决定**

- `WorkspaceFileAccess.resolve` 是唯一做文件批准的地方；它两次调用 `authorize`，两次的 `needed` 都写成 `zone == WorkspaceZone.outside`（`lib/core/services/workspace/workspace_file_access.dart:64-69,83-88`）。`resolve` 的输入里已有 `write` 标志（`workspace_file_access.dart:24-28`），调用方 `write_file`/`edit_file` 传 `write: true`（`workspace_tools_service.dart:1192,1270`）。
- sandboxed 模式下 outside 根本不问：直接抛 `path_outside`（`workspace_file_access.dart:100-105`）；所以"必批准"只在 native/桌面侧有实际意义。
- `ToolCallPermission.authorize` 只接收一个 `needed` bool；`conversationId`/`workspaceId` 等用于验证上下文，`requestedPath`/`realTarget` 只用于展示卡片（`lib/core/services/conversation_tool_permissions.dart:226-290`）。一次批准只对这一次调用有效（`_approvedOnce`，同文件 `:191,233`）。
- 会话设为 full access 时直接放行（`conversation_tool_permissions.dart:234-237`）；审批服务缺失则拒绝（`:255-260`）。
- 另外还有一条独立的网络路径批准（native 且非 full access 时，`networkTargetForApproval` 命中才问），与 zone 无关（`workspace_file_access.dart:30-48`）。

**能不能按前缀**

- 没有现成的按前缀批准入口：`authorize` 的签名只有 `needed` bool 参与判断；`requestedPath`/`realTarget` 只被透传给卡片展示，不改变"问不问"。
- 但"问不问"的判定只在一个方法里，且 zone 本身就是由宿主前缀归类出来的（`workspace_paths.dart:300-312`）；所以按前缀决定在机制上可行，需要改的是 `WorkspaceFileAccess` 两处 `needed` 的表达式（或抽成一个策略方法），并保证两处一致。
- 已有的"按前缀拒绝"先例正是 skills 的 `.bundled-` 保留前缀（`workspace_file_access.dart:114-131`）：它证明前缀判断已经有落点，只是当前只用于拒绝写，不用于批准。

**现有的按区差异（都是行为差异，不是批准差异）**

- `skillsOnly`：zone 必须是 skills（`workspace_file_access.dart:93-99`）。
- external 只读挂载：写操作拒绝 `mount_readonly`（`workspace_file_access.dart:106-113`，判定在 `workspace_paths.dart:73-75`）。
- skills 保留前缀：写拒绝 `path_outside`（`workspace_file_access.dart:114-120`）。
- `tmp` 的元数据被标成临时（`workspace_tools_service.dart:690`），prompt 把它描述为 ephemeral（`:447-448`）。
- 工具开关按 workspace，而不是按路径（`workspace_tools_service.dart:120-122`）；shell 的批准是 workspace 级设置（`:762-763`，字段在 `lib/core/models/workspace.dart:10`）。

## 3. 同步/备份排除

**结论**：三套现成机制分别管三种范围——工作区同步按目录名剪枝、备份只认白名单根并单独剪 `sessions/<id>/tmp`、插件同步只导出单个 `<id>` 目录并在目录内排除少量路径；把草稿放进 `<appData>/plugins/.drafts` 可以同时避开同步与备份，把草稿放进工作区则两条路都要新加排除。

**插件目录与备份/同步的关系**

- 备份的文件类资产只有固定白名单：`upload`、`images`、`avatars`、`fonts`、`skills`、`workspaces`、`sessions`、`generations`，没有 `plugins`（`lib/core/services/backup/data_sync.dart:313-329`）；范围选择也只在这几个根上展开（`lib/core/models/backup_scope.dart:57-68`）。
- 代码注释明确写了插件目录"a face the backup archive does not carry"（`lib/utils/app_directories.dart:154-158`）；所以插件代码与 `data/` 目前都不进 Kelivo 兼容导出。
- LAN 同步的插件是"行 + 每插件一个目录 blob"：`plugins` family 注册在 `lib/core/services/sync/sync_family_registry.dart:610-619`，`kindPluginDir = 'plugin-dir'`（`lib/core/services/sync/sync_models.dart:1079-1086`），落地入口是 `SyncDataPlane.applyPluginBlob`（`lib/core/services/sync/sync_data_plane.dart:1044-1062`）。
- `PluginDirectorySync.exportZip(pluginId)` 只列 `_pluginDir(pluginId)` 一个目录（`lib/core/services/plugins/plugin_directory_sync.dart:43-78,409-414`），不会导出整个 plugins 根。
- 目录内的排除清单是 `_travels`：`.sync-*` scratch、`.superseded/`、`.install.json`（`plugin_directory_sync.dart:232-249`，scratch 判定在 `:405-407`）。
- `.trash` 是 plugins 根下的兄弟目录（`plugin_catalog.dart:410-434`），catalog 的 `scan()` 会跳过所有点开头目录（`plugin_catalog.dart:54`），所以它既不是插件也不参与 per-id 导出。

**工作区里的"子目录不参与"先例**

- LAN 工作区内容同步按目录名在任意深度剪枝：`.git`/`.svn`/`.hg`/`.jj` 与 `node_modules`、`.venv`、`build`、`dist`、`target`、`out`、`.dart_tool` 等（`lib/core/services/sync/workspace_content_index.dart:72-102`），判定函数是 `workspaceDirectoryCarries`（`:126-131`），walk 在 `:194-200` 跳过它们。
- 备份的 `_listFilesSync` 对 `sessions` 根单独剪掉每个会话的 `tmp` 子目录（`data_sync.dart:1404-1408`）；这是"某个子目录不进备份"的直接先例。
- 工作区同步有按工作区的开关（`WorkspaceContentSync.setEnabled`，`lib/core/services/sync/workspace_content_sync.dart:694-721`），但备份没有按工作区的开关：备份只认 `BackupCategory.workspaces` 这个全局类目（`backup_scope.dart:1-18,57-68`）。
- 现有草稿在 `<appData>/plugin-drafts`，与 `plugins` 平级（`app_directories.dart:160-166`），`PluginDrafts` 自己也写明"no database row, no sync, no backup"（`lib/core/services/plugins/plugin_drafts.dart:77-81`）；provider 从 `getPluginDraftsDirectory()` 取根（`lib/features/plugins/providers/plugin_provider.dart:174-184`）。它今天不进同步/备份，是因为它在所有被遍历的根之外，而不是因为某个排除规则。

## 4. 运行时重载

**结论**：要重载只能先丢运行时（`PluginWebClient.stop` → `PluginRuntimePool.release` → dispose），下一次 acquire 时 `_create` 重新读 manifest 和文件、重新组文档；没有"原地重载文档"的入口，`refresh` 和 install 都不会触发这件事。

**入口与文档生命周期**

- 一个运行时的文档只加载一次：`PluginWebClient._create` 读 manifest、`documentFor` 组 HTML、`runtime.load`，之后所有 render 都走同一文档（`lib/core/services/plugins/plugin_web_client.dart:237-277`）；文档注释明确"the document is loaded once"（`:279-287`）。
- 丢文档的入口是 `stop(pluginId)`：移除 `_runtimes` 并 `_pool.release`（`plugin_web_client.dart:223-228`）；池层 `release` 会 dispose 运行时（`lib/core/services/plugins/plugin_runtime_pool.dart:106-113`），池满或空闲 30 分钟也会释放（`:131-148,155-166`）。
- 主题切换与面板打开都只是 `evaluate` 脚本，不重载文档（`plugin_web_client.dart:185-211`，`plugin_web_host.dart:204-221`）。
- `PluginSlotView.reload()` 只是再问一次同一个运行时（`lib/features/plugins/widgets/plugin_slot_view.dart:98-118`），不会让新的 JS/HTML 生效。

**谁现在会 stop**

- 更新内置版本：`PluginProvider.update`（`plugin_provider.dart:461-470`）。
- 禁用：`setEnabled(false)`（`:549-559`）。
- 卸载：`remove`（`:562-571`）。
- 平台把页面拿走：`onPageDropped`（`:703`）。
- 安装草稿 `installDraft` 不 stop：它只 `catalog.install` + `_afterInstall`（`:191-196`），而 `_afterInstall` 只 `refresh` + 发布同步行（`:543-547`）。也就是说，覆盖一个正在运行的插件时，旧文档会继续跑到下次被 stop/evict。

**`.install.json` 与"用户改过"**

- `.install.json` 存的是 `source`、`version`、`installedAt` 和安装当时的 `codeHash`（`lib/core/services/plugins/plugin_install_record.dart:20-45`）；`codeHashOf` 排除 `data/` 和所有点开头的段（`:87-115`）。
- 文件被改后没有任何代码回写这个记录；`PluginCatalog.isModified(id)` 每次用当前 `codeHashOf` 与记录里的 `codeHash` 现算比较（`plugin_catalog.dart:398-408`）。`Provider.refresh` 只在"有可更新版本"时才问这个值（`plugin_provider.dart:393-397`）。
- 结论上的含义：只要工作区工具改了已装插件目录里的代码文件，`isModified` 下次被问就会变成 true，不需要额外的"脏"标记；但也没有东西在写完后主动刷新列表或运行时。

**`PluginProvider.refresh` 现在做什么**

- `refresh()` 重扫 catalog、为每个条目构造 `PluginSummary`（含可更新版本与 `modified`）、为启用的插件重写同步行、重算 `selectionActions`、刷新 usage 接收者、预热主题插件并挂上生成事件；不 stop 任何运行时，也不读草稿（`plugin_provider.dart:370-434`）。

## 5. 安装动作还剩什么

**结论**：`plugin_install` 与 `PluginCatalog.install` 不是重复实现，而是"同意/会话归属"与"磁盘事务"两层；草稿若变成普通文件夹，安装可收敛成"读一次 manifest 做卡片 → `catalog.install(folder)` → 清理源"，但 catalog 的"复制到 staging 再换入"和工具层的"单独批准、安装后不重载"都仍是现状的一部分。

**`plugin_install` 工具现在做什么**

- 工具 schema 只收 `draftId`（`lib/features/plugins/creator/plugin_creator_tools.dart:123-143`）。
- handler：按会话打开草稿 → 读 manifest → 查同 id 的已装版本（用于卡片显示 "replaces"）→ 请求安装批准 → `provider.installDraft` → 成功后删除草稿（`lib/features/plugins/creator/plugin_creator_service.dart:153-201`）。
- 批准走自己的卡片，并且刻意绕开 `ToolCallPermission.authorize` 的 full-access 快捷方式：拿到 `byFullAccess` 就重问，最多三次（`lib/features/plugins/creator/plugin_creator_install.dart:27-53`）。
- `provider.installDraft` 调 `catalog.install(draft.directory, source: 'creator')`，然后 `_afterInstall` 刷新列表并发布同步行（`plugin_provider.dart:191-196,543-547`）；草稿删除在 provider 之外（`plugin_creator_service.dart:195`）。

**`PluginCatalog.install(Directory)` 现在做什么**

- 先校验：`plugin.json` 存在、能解析、manifest 合法、entry 文件存在（`lib/core/services/plugins/plugin_catalog.dart:142-157`）。
- 再把源目录整棵复制到 `<id>.new` staging（`:159-176`），由 `_commitInstall` 完成换入（`:247-263`）。
- 换入规则：旧目录若被用户改过，先把旧代码整体移到 `<plugins>/.trash/<id>-<stamp>/`；没改过就只删代码；随后把 staging 的文件复制进来，但从不复制 `data/`（`:247-272,313-336,410-434`）。
- 最后写 `.install.json`，记录 source/version/安装时刻的 codeHash（`:369-386`）。
- 它不做批准，不刷新 provider，不发布同步行，也不 stop 运行时——这些都在调用方。

**能不能合并**

- 不能把批准并进 catalog：`catalog.install` 也被普通文件夹导入、zip/GitHub 导入使用（`lib/features/plugins/widgets/plugin_import_flow.dart:263` → `plugin_provider.dart:494-500`），这些路径没有插件安装卡片的会话上下文；内置样例走 `installBuiltin`，同步落地走 `PluginDirectorySync`，也都不经过它。
- 可以合并的是草稿侧那一段：现在 `plugin_install` 用 `PluginDrafts.manifest` 为了卡片再解析一次（`plugin_drafts.dart:213-233`），而"为了卡片先校验、安装时再校验一次"已有通用入口 `readPluginImport`（`lib/core/services/plugins/plugin_import.dart:59-101`，注释说明了这个有意重复）。草稿若就是普通文件夹，卡片校验可以直接复用它。
- "移进 `plugins/<id>`"不是现状：catalog 是复制 + staging 换入，不是 move；且安装完成后源目录由调用方删除（`plugin_creator_service.dart:195`）。
- "重载"不在 install 里：见第 4 节，安装后不会停运行时。

## 对 A/B 的硬约束（由上列事实直接推出）

- A 的"草稿免批准、已装代码要批准"不能只靠新增 zone：文件工具里现在只有 outside 会触发批准，任何内部 zone 一律不问；需要在 `WorkspaceFileAccess.resolve` 的两处 `needed` 上加按 zone/前缀（以及可选的 `write`）的策略。
- A 把草稿放在 `<appData>/plugins/.drafts/` 时，"草稿不导出、不同步"天然成立：plugins 根不在备份白名单，插件同步只导 per-id 目录，catalog 扫描跳过点开头目录；若把草稿塞进某个 `<id>/` 内，则要改 `_travels`，否则会随该插件的 blob 走。
- A 稿里"运行中的页面会重载"目前没有实现支点：写入或安装后必须显式 `PluginWebClient.stop(id)`，下一次 render 才会读到新文件。
- B 把插件做成工作区，app 代码就落进了备份根（`workspaces`）和 LAN 同步面（两者默认开启）；备份没有按工作区排除，只有全局 `BackupCategory.workspaces`，工作区同步只有一个按工作区开关。B 稿写的"同步/备份必须排除它"需要新机制，而 A 的落点不需要。
- B 稿里的"这个工作区设成每次编辑都问"不存在：文件批准是会话级 `ToolPermissionMode`，工作区级只有 `shellNeedsApproval` 这一个批准开关（外加 `disabledTools` 的工具开关）。
- 安装的"校验 → 移进 → 登记 → 重载"四步里，现状是"校验 → 复制/staging 换入 → 写 `.install.json` + 发布同步行 → （缺）重载"；批准与源清理留在工具层。
