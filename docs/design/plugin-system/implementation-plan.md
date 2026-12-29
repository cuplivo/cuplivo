# 插件系统：P0 继承与实施计划

> 输入：试验分支 `feat/exp-plugin` 的逐文件盘点（`.tmp/recon/exp-plugin-inventory.md`）。
> 目标：把已经跑通的部分**按职责拆分**搬进 `feat/plugin`，不留 god object、不留插件 id。
> 本文只写怎么搬；要什么见 `architecture.md`，对外形状见各轮次文档。

## 1. 两个基线不一样，这是第一风险

试验分支在 **4.8.0** 上，本分支在 **5.0.0**（`5ebfef2c6`）。宿主侧的 diff 里，
插件接线与"反向基线漂移"混在一起，**只有能单独说清的那几个 hunk 可以搬**。

已核实**不能照搬**的一处：`lib/desktop/desktop_tab.dart:11`。
试验分支把 `lanSync` **替换**成了 `plugins`：
`{chat,translate,storage,settings,markdownImage,plugins}` vs 本分支 `{…,lanSync}`，
并且删掉了 `AppTool.lanSync => DesktopTab.lanSync` 的映射。
照搬会**静默删掉 LAN 同步的桌面 tab**。必须改成加法：保留 `lanSync`，追加 `plugins`。

同理，`settings` 与 `side_drawer` 的插入点也都要重读本分支（5.0.0 多了
`SettingsSearchDestination`、harness tailcat、subagent 路由）。

## 2. 逐文件处置

> **导入面已核**（`D:\Projects\.worktrees\089wkfcf\cuplivo-feat-exp-plugin` 的 14 个插件 .dart 文件）：
> 引用的宿主机文件在本分支**全部存在**；`package:` 依赖里只有 `wasd` 是新加的，
> `collection / http / path / provider / flutter_inappwebview` 本分支都有。
> 唯一断掉的是 `plugin_host_api.dart → token_quota_service.dart`（本就要删）。

### 原样搬（2 个，零宿主耦合、无插件名）

> 轮 2 把界面统一到消息 GenUI 之后，试验分支的面板模型与渲染器**不再搬**（见"丢弃"）。
> 原计划的 5 个因此缩到 2 个。

| 文件 | 行数 | 为什么可以原样 |
| --- | --- | --- |
| `core/services/plugins/plugin_manifest.dart` | 368 | 能力矩阵就是安全模型；纯 Dart |
| `core/services/plugins/plugin_data_store.dart` | 125 | 路径安全（含 Windows 设备名）、原子写、按 store 串行 |

**丢弃（因轮 2 作废）**：`plugin_panel.dart`（11 节点模型）、`plugin_panel_view.dart`
（树 → widget 渲染器）、`plugin_footer.dart`（`{schema:1,panel}` 信封）、
`plugin_panel_page.dart`（面板页）。槽位改由 GenUI 渲染：表 → 内核序列化器 → DSL →
`GenUiNode`。这四份一共约 550 行，不再进主分支。

### 改写（3 个）

| 文件 | 行数 | 问题 | 改法 |
| --- | --- | --- | --- |
| `plugin_service.dart` | 1246 | 8 个职责；`installTokenQuota/installPersonalTrack`；构造函数里跑自测并往系统临时目录写东西；`ChangeNotifier` 里直接用 `dart:io`；两套能力 switch | 拆成 §3 的 5 个类；删自测与两个 install 捷径 |
| `features/plugins/pages/plugins_page.dart` | 389 | 按钮与空态里写死两个插件名；带插件专属授权弹窗；全英文硬编码（试验分支 **零 ARB**） | 通用列表 + 全部进 ARB（主文件 `app_en.arb` 起手） |
| `features/plugins/services/token_quota_service.dart` | 208 | 第二套余额栈，按名字匹配 openrouter/moonshot/siliconflow/deepseek；与 `ProviderBalanceService.fetchBalance` 重复 | **删除**，改用宿主现有的 `ProviderBalanceService` |

### 保留但要改（4 个）

- `plugin_runtime.dart`（265 行）：保留，但本分支没有 `wasd`——见 §4。
- `plugin_host_api.dart`：保留 `providers.list` / `usage.summary`，去掉对 `TokenQuotaService` 的依赖。
- `plugin_workspace_page.dart`：隔离设置（CSP、禁网络加载、外链取消、`cuplivoBridge` 逐次能力检查）都留着；
  把写死的 `openProviders` 动作参数化。**注意它 `blockNetworkLoads:true` 与宿主代发 http 并存**
  （盘点矛盾 #4），要么写清"页面不能联网、但请求可由宿主代发"，要么把代发能力从 workspace 面移除。
- `plugin_footer_slot.dart`：不搬（它写的是"一个页脚"），由通用的 `PluginSlotHost` 取代。
- `plugin_icon.dart`：**不搬**。图标改由插件自带 `icon.svg`（`flutter_svg` 渲染），
  宿主不再打包任何图标集，也就不需要 `lucide_adapter` 的映射。

### 丢弃

`assets/plugins/token-quota|personal-track|workspace`（改成通用样例后重写）、
`.scratch` 里的 11 个 HTML mockup、`PluginService` 的自测、
`ownsTool` / `installWorkspaceSample`（零调用者）、`background.json`（写了没人读）。

## 3. 拆分：五个类，一个表

| 类 | 职责 | 来自 |
| --- | --- | --- |
| `PluginCatalog` | 扫描、安装、卸载、启用/停用、置顶、能力冻结 | `PluginService` 前半 |
| `PluginRuntimeHost` | 每插件一个常驻 isolate（actor）、`load` 一次、串行排队、空闲回收、超时即杀并重建 | `plugin_runtime.dart` |
| `PluginDataStore` | 每插件 KV 与文件 | 原样 |
| `PluginScheduler` | tick 策略（仅前台，15 s 轮询 `backgroundInterval`） | `PluginService` 里的 Timer |
| `PluginSlotHost` | 槽位渲染、缓存、invalidate、动作分发 | 新写（`plugin_footer_slot` 不搬） |
| `HostOperations` | **一张表**：op 名 → 所需能力 → handler → 上限 | 合并两套 switch（矛盾 #5） |

`HostOperations` 是安全收口：WebView 的 `workspaceCall` 与 Lua 的 `_hostCall`
从此走同一张表，不再各有一套（试验分支的交接书自己把这条列为要修的）。

## 4. 依赖与二进制

- `wasd: ^0.6.2` 进 `pubspec.yaml`；锁版本（ABI 用测试钉住）。CI 跑
  `flutter pub get --enforce-lockfile`，所以**锁文件必须与 pubspec 同一个提交**。
- `lua.wasm` 是二进制资产（试验分支 580 957 B；`NOTES.md` 写的 580 381 B 是另一次构建，已过时）。
  **构建配方现在在 gitignored 的 `.scratch/` 里**，这等于不可复现。
  处置：把 `bridge.c`、`bootstrap.lua`、`build.ps1`、wasi-sdk 版本与编译参数搬进
  `tool/lua-plugin-runtime/`（入库），并在那里记下产物的 sha256；
  资产仍提交二进制（和 `mermaid.min.js` 同一种做法），CI 只校验 sha256，不重新编译。
- `AppDirectories` 本分支没有插件目录（已核：它用 `static Future<Directory> getXDirectory()`
  + `_ensureSubdir` 的形状），加两行：
  `static Future<Directory> getPluginsDirectory() => _ensureSubdir('plugins');`
- 图标：清单的 `icon` 是插件目录内的相对 `.svg` 路径（已实现并有测试）；没有 `icon` 时画一个通用方块。
  宿主不再需要 `lucide_adapter` 的图标映射。

## 5. 盘点发现的 7 处自相矛盾，当验收项

搬过来不算完，下面每条都要在 P0 结束前有结论（修掉或写进非目标）：

1. 交接书说"宿主没有 token-quota 专属代码"，而 `plugin_service.dart:795-811` 有 `installTokenQuota()`。
2. 交接书说捷径在 `main.dart`，实际在 `plugin_service` + `plugins_page`（文档指错文件）。
3. `plugin_manifest.dart:147-149` 拒绝 `runtime:'wasm'`，但每次 dispatch 都在跑 `lua.wasm`；
   `manifest.runtime` 从未被读取。
4. workspace 页 `blockNetworkLoads:true` 承诺"无网络"，但 `workspaceCall('http')` 让宿主替它出网。
5. 一个 `storage` 能力，两套词汇：Lua `store` vs WebView `state.*`/`data.*`。
6. `panelVisibleEverySec` 与 `panelTitle` 只在 manifest 里被解析，从未被消费。
7. `background.json` 每 tick 都写、没人读；`ownsTool` 零调用者；构造函数里的自测会装一个插件到系统临时目录。

## 6. 测试现状与要补的

能直接搬：`plugin_manifest_test`（纯 Dart）、`plugin_data_store_test`（真临时目录）、
`plugin_runtime_test`（**需要真 `lua.wasm` fixture**，走 `rootBundle`）。

**不搬**：`plugin_footer_test`、`plugin_panel_view_test`、`token_quota_service_test`
（面板模型与第二套余额栈都已作废），以及 `PluginService` 的自测。

**完全没测过的**：`PluginService`、调度器、页脚槽位、workspace 桥。P0 至少要补：
目录扫描与启用状态、能力扩张升级的重新授权、槽位缓存与 invalidate、超时后重启。

## 6.5 P0 落地状态（截至本次交付）

| 片 | 状态 | 证据 |
|---|---|---|
| `wasd` + `lua.wasm` + 运行时 | ✅ | `plugin_runtime_test`（2） |
| 清单与 16 能力冻结 | ✅ | `plugin_manifest_test`（14） |
| 能力门（单表 + 拒绝文案） | ✅ | `plugin_capability_gate_test`（5） |
| 插件目录（扫描/安装/卸载/启用/内置样例） | ✅ | `plugin_catalog_test`（9） |
| 宿主（目录→隔离→Lua→GenUI） | ✅ | `plugin_host_test`（5） |
| 创造套件只读工具 | ✅ | `plugin_creator_test`（4） |
| 日志环 | ✅ | `plugin_log_ring_test`（3） |
| 列表数据层 | ✅ | `plugin_summary_test`（2） |
| 槽位渲染 + 多插件堆叠 | ✅ | `plugin_slot_view_test`（3）/ `plugin_slot_strip_test`（2） |
| 页脚接线（U3-A） | ✅ | `chat_input_section.dart` 插入 `PluginFooterSlot` |
| 设置入口 + 列表页 | ✅ | 6 个 ARB 键 × 7 语言，`translate.py check` 全绿 |
| 第一个内置样例 `cpl-hello` | ✅ | 资产安装 → 渲染，`plugin_catalog_test` 覆盖 |

合计 **52 条测试**。未做：详情页、卸载确认的数据处置 UI、workspace/WebView、
同步 family、事件刷新、Creator 四个工具的完整接线（只有 check/try）。

## 7. 顺序

1. `wasd` + `lua.wasm` + `AppDirectories.pluginsDirectory()` + 运行时 fixture 测试跑通（最小风险）。
2. 2 个原样文件 + 它们的测试。
3. `PluginCatalog` / `PluginDataStore` 接线，删 `PluginService`。
4. `HostOperations` 一张表，两个入口改走它。
5. 宿主接入点（settings / drawer / desktop tab）——**全部加法**，每处先写"现有 tab 列表不变"的守卫。
6. `PluginSlotHost` + 页脚槽位（P1 的第一块）。

每步的门禁：`dart analyze --fatal-infos lib test`、
`flutter test test/core/services/plugins/ test/features/plugins/`、触及 UI 时对应 widget test。
