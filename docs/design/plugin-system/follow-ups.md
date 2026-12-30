# 插件系统：后续工作与接缝

> **本文件是出处，不是活清单。** 状态与排期只在 [`todo.md`](todo.md) 维护；这里保留每条
> 「为什么现在不做、接缝在哪、什么信号说明该做了」的原始论证。

> 你要求「留下文档说明后续要做的东西，以及实施要留的接缝」。这份就是。
> 规则：每条都写**为什么现在不做**、**接缝留在哪个文件/类型**、**什么信号说明该做了**。
> 不做的事情如果不留接缝，就不是推迟，是埋雷。

## 0. 已经查实的两个硬事实（决定了下面第 1 条）

读 `ui_surface_controller.dart:142-175` 与 `ui_surface_state.dart:33-57` 得到：

1. **源一变化就 `_epoch++`**（`updateSource` 里 `reset` 为真时），而 GenUI 的节点 key 是
   `ValueKey((controller, id, epoch))`（`genui_node.dart:150,192`）——所以每次重渲染，
   元素都被重建，**焦点与光标位置必然丢失**。
2. **源一变化就把输入状态重置成默认值**：`_state = UiSurfaceState.normalize(parsed.program)`
   没有把旧 inputs 传进去（`ui_surface_state.dart:35` 的 `inputs = const {}`）。

第 2 条直接影响产品：页脚里放一个开关，宿主每 60 秒 invalidate 一次 → 用户刚拨的开关
**每分钟弹回去一次**。这不是"以后再说"，是 v1 必须解决（见轮 R2c）。

## 1. 重渲染保状态与焦点（v1 内解决，轮 R2c）

- **要什么**：重渲染后输入值、焦点、光标都在。
- **接缝**：
  - 状态：宿主在 `updateSource` 之前取 `controller.state.inputs`，之后用
    `controller.setInputs(旧值, token: controller.token)` 回填——纯宿主侧，不动 GenUI。
  - 焦点：`GenUiInteractions` 内部已有按 id 的 `_FocusTarget` 注册表
    （`genui_interactions.dart:97 registerFocus`），但没有公开的"按 id 取焦点"。
    加一个 `requestFocus(String id)` 即可，约 10 行。
- **信号**：写 P1 的页脚 widget 测试时，如果"拨开关 → 触发 invalidate → 值还在"这条通不过。

## 2. `onChange`：输入即时回调 Lua

- **为什么推迟**：每次回调 = 一次 dispatch（稳态 ≈95 ms（6 节点），但每次都要重渲染并可能丢焦点）；
  文本输入永远不能在每次按键回调，只对离散控件有意义。
- **接缝**：GenUI catalog 增加一个动作（与 `Ask`/`Reset` 并列），
  `GenUiInteractions.activate` 里多一个分支 → 宿主转成 `action.invoke{slot, id, value}`。
  `Ask` 携带输入值的形状不变，插件已写的代码不用改。
- **信号**：有插件作者明确提出"开关必须立刻生效"，或用户抱怨"要点两下"。

## 3. `Progress` 组件

- **为什么现在加**：页脚的进度条需要它（R2b 已把"统一到 GenUI"定下来）。
- **接缝（已核，一共 6 个文件）**：
  1. `catalog/ui_catalog.dart` — 一条 `UiComponentSpec('Progress', properties: {label, value, unit?, tone?}, textPolicy: layout, semanticFields: ['label'], example: …)`；
  2. `catalog/ui_guidance.dart` — `uses` 映射与分组（测试要求它与 catalog 的键集合完全一致）；
  3. `widgets/genui_node.dart` — `switch` 加一臂；
  4. `widgets/genui_progress.dart` — 新建（约 60 行：label + 行内条 + 百分比）；
  5. `test/features/intelligent_ui/catalog_test.dart:10` — **钉住了组件名集合**，必须把 `Progress` 加进去；
  6. `test/features/intelligent_ui/guidance_test.dart:59` — 钉住 `uses`/分组与 catalog 一致。
- **不要动**：`UiCatalog.version` 保持 `kelivo.native/1`（加法不破旧消息）。
- **信号**：现在——页脚要画进度条。

## 4. 真·后台刷新

- **为什么推迟**：试验分支用 `Timer.periodic`，只在应用进程活着时跑。
- **接缝**：`PluginScheduler`（P0 拆分时就留出来的类）；将来接 Android WorkManager /
  Windows 计划任务 / iOS BGTask，策略（电量、网络、鉴权失败）在它内部。
- **信号**：某个插件要求"应用关着也刷新"。在那之前，界面上只说"应用打开时刷新"。

## 5. 插件数据同步

- **接缝**：`kSyncFamilies` 加一条 family（全仓唯一带守卫测试的注册表），
  目录走 blob 平面（对齐 `SyncBlobEntry.kindSkillDir`）。
- **约束**：**永远不进 Kelivo 兼容归档**（`_assetRoots` 不加 `plugins`），否则违反 B1。
- **信号**：R3 定下来就要做；P4 阶段。

## 6. 主题 token

- **接缝**：`main.dart` 的主题闭包抽成 `themeDecorators` 列表（约 5 行）；
  `ChatBubbleStyleOverrides` 补 `fontWeight`/`fontFamily`/`padding` 三个字段。
- **信号**：做 cpl-abyss 时。

## 7. WebView 面升级成 workspace app 约定

- **为什么推迟**：v1 的 WebView 面是单文件 HTML（试验分支已验证隔离参数）。
- **接缝**：`workspace` 槽位；已有 `docs/workspace-web-apps.md` 的
  `kelivo.readJson/saveJson` 与 `WorkspaceAppStorage`（CAS + 原子写）可复用。
- **信号**：插件页面需要多个文件或需要持久化超过单文件时。

## 8. 插件自带 wasm 模块

- **为什么推迟**：issue 原话是"之后再说"；v1 只跑 Lua 源码。
- **接缝**：manifest 的 `runtime` 字段（现在只接受 `lua`）+ `PluginRuntimeHost` 的实例化分支。
- **信号**：有插件需要 Lua 之外的性能或语言。

## 9. 消息按钮条上的插件动作

- **为什么推迟**：v1 的 `chat.message.actions` 只进"更多"菜单；按钮条是人工策展的。
- **接缝**：`MessageActionSpec` 加一个 `rowVisible` 谓词。
- **信号**：某个动作高频到必须一点就有（比如"朗读"）。

## 10. 前置库与 ABI 版本协商

- **要什么**：前置库（`to_genui`）与 `lua.wasm` 各自版本化，宿主启动时校验两者兼容。
- **接缝**：前置库首行注释写 `-- cpl-prelude 1`；dispatch 请求里带 `prelude: 1`；
  不匹配时拒绝启用该插件并给出可读原因。
- **信号**：第一次改前置库的序列化格式时。

## 11. 插件市场 / 签名 / 自动更新

- **非目标**：v1 只从本地目录与内置样例安装。
- **接缝**：`PluginCatalog.install(PluginSource)` 已经是唯一入口，
  远程源只是多一种 `PluginSource`；签名校验放在同一处。

## 12. 常驻运行时的生命周期（已采用，轮 2d 改判）

- **已采用**：每插件一个常驻 isolate + 一个常驻 Lua state，加载一次；
  实测首次 ≈220 ms、稳态 **≈95 ms（6 节点）**（前 50 次约 33 ms），无退化，插件报错不毁状态。
- **Kernel 侧已经改好并验过**：`bridge.c` 静态持有 `lua_State`（硬错误才丢弃重建）+ 新增 `op:'load'`。
- **还欠的生命周期行为**（P0/P1 落地时补，每一条都要测试）：
  - **实例回收**：wasm 实例跑久了会从快档掉到慢档（2 节点 21→56 ms、6 节点 33→95 ms；
    原因在实例的堆而不是 Lua 状态，`lua_close` 无效）。每 N 次调用（建议 200，可配置）重建
    isolate 可回到快档，摊薄约 1 ms/次。**默认开，但不激进**——页脚 56 ms 本身可接受。
  - 空闲回收：N 分钟无调用 → 杀 isolate（建议 5 分钟，可配置）；
  - 进后台 → 杀（移动端内存）；
  - 禁用/卸载 → 立即杀并等 in-flight 调用结束（I7 的顺序：flush → close → 杀）；
  - 超时 → 杀，下次调用重建；界面显示"重启中"而不是错误；
  - 内存上限：一个插件把 state 养到几百 MB 时要能被发现（先记录，暂不处理）。
- **回退门**：切回甲只需把 `bridge.c` 的 `lua_close` 放回每次调用后。

## 12. 插件数据同步：接线（v1 之后，核心已就绪）

- **已经做完的**（`feat/plugin`）：
  - 清单 `sync.merge` 按路径声明合并口径（`plugin_manifest.dart`，默认 LWW）；
  - `PluginDataMerge`：union 按**整条记录**去重、输出**规范顺序**（顺序不定会让两端哈希
    永远不同、持续重发）；
  - `PluginDirectorySync`：整目录 zip + 内容哈希 + 逐文件 LWW + union 合并 + 加固解压；
  - `plugin_sync_convergence_test.dart`：两台设备双向一轮后**字节一致**、第二轮是不动点。
- **没做完的**：接进同步引擎。
- **为什么现在不接**：引擎的目录同步是**按业务表逐行驱动**的（`SkillDirectorySync` 挂在
  business row 上），插件没有表行。硬接要么加一张表（违反底线 1：schema 不变、导出保持
  Kelivo 兼容），要么改引擎路由。两条都不是能在验收前安全落地的改动。
- **两条候选路**：
  - A｜走已有 KV 平面（`businessPreferences`）：每文件一个 key，base64 + 哈希；不动 schema，
    受预算上限约束。
  - B｜新增一个不依赖表行的 family：干净，但要动 `blob_sync` / `sync_engine` / `sync_data_plane`
    三处路由，那套被评审过 20 个切片。
- **接缝**：`PluginDirectorySync` 已经是独立类，不依赖任何 UI 或数据库；接线方只需要
  「拿到 zip、给出 remoteIsNewer、传入 mergeRules」。
- **还欠的两件**：
  1. 「仅本机」开关（关闭整个插件：代码 + 数据），状态本身走 `readLocalOnlyKeys`；
  2. 删除的墓碑：本机删插件后，对端不应把文件推回来。

## 13. 剩余样例（cpl-new-words / cpl-chinese-checkers / cpl-abyss / cpl-mini-phone）

- **现状**：内置样例只有 `cpl-hello` 与 `cpl-token-ratio`（后者是完整的用量统计：
  ledger + footer + WebView 面板）。
- **为什么没做**：每个样例都要先开一轮 UI 过目（用户要求），而它们的槽位
  （`selection.actions`、`chat.webview`、`theme.tokens`、`workspace`）目前**只有会话槽位
  `sidebar.footer` / `composer.header` / `composer.footer`
  与面板被挂进界面**——样例做出来会渲染不到任何地方。
- **先决条件**：把对应槽位挂进宿主界面（这是"槽位契约"那半边的活），样例才有意义。

## 14. 三轮评审仍未修完的（按严重度，每条都有出处）

第三轮评审（提交前）留下的，post-v1：

| 严重度 | 问题 | 为什么没做 |
| --- | --- | --- |
| 7 | guest 内存没有上限（wasm memory 无 max），请求/响应也不设界 | 要改 `bridge.c` 并重编内核；本机没有 wasi-sdk |
| 5 | 账本 60 KiB 上限，约 350 条/天之后**静默**停止记录 | 同上游根因（内核 64 KiB 回复缓冲）；目前用每日汇总兜住读侧，写侧是数组重写 |
| 5 | append 是 read-then-write，store 的锁是 per-call，两条并发会丢一条 | 需要 store 提供事务式 read-modify-write |
| 4 | R2c 的焦点半边未实现（输入值带了，焦点/光标没带） | 需要 `GenUiInteractions.requestFocus(id)` 公开接口 |
| 3 | 详情页用 Material 的 `SwitchListTile`/`ListTile` | 纯粹没用 app 自己的组件，不影响行为 |
| 2 | `recordKey` 声明了但合并器不读（整条记录去重已经够） | 是设计问题不是 bug：要么删字段，要么让它可以按 key 覆盖旧值 |
| 3 | `.tmp`/`.bak` 会被导出但接收端读不到 | 与 store 的原子写有关，接线同步时一起处理 |

已验证但**没有生产调用方**（接线前必修）：删除不会传播（墓碑）、LWW 是整体而非逐文件、
合并结果无上限、I8 的版本化读只没实现、`stop()` 与启动中的 `_starting` 竞争。

## 15. 同步接线的余项（已接的就不再列）

已接：实体 kind、family、`plugin-dir` blob、清单摘要与文件夹哈希合并、取/落地/
记账/服务、安装写行与卸载删行、每插件「仅本机」开关、协议 12。

还没做，按影响排序：

1. **两引擎端到端测试**：目录层面（`plugin_sync_convergence_test`）与契约层面
   （hash/zipToCache）都有测试，但"两台设备各跑一个 `SyncEngine` 把插件传过去"
   还没有人跑过。这是接线唯一的空白证明。
2. **删除不传播**：卸载会删行，但对端读到"缺失"会当成对端删除吗？业务行的删除
   语义需要一次确认（`applyZip` 只写不删）。
3. **行里的 `dirHash` 会变旧**：安装时写一次，之后文件夹变了不同步更新。清单摘要
   用的是实时哈希，所以同步正确，但行里的字段会腐坏；下次读它之前要修。
4. **`stop()` 与启动中的 `_starting` 竞争**（评审 L8）：停用可能留下一个跑旧
   gate 的 isolate。
