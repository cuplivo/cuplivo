# 决策记录：插件系统

> 每一轮一个决定，按轮次追加。目标书是输入，本文件是**已定的**结果。
> 目标书：`docs/design/plugin-system/architecture.md`

| 轮 | 决定 | 结论 | 落下的东西 |
| --- | --- | --- | --- |
| 1 | 沙箱后端 | **A｜真 WASM**，引擎用 `wasd`（纯 Dart 解释器），不是 `wasm_run` | 直接继承试验分支的 `lua.wasm`（Lua 5.4.7 + `bridge.c`，580 381 B）与 ABI；不再评估 `wasm_run` / `lua_dart` |
| 2 | 插件界面词汇 | **B｜统一到消息 GenUI**（判 revise 后选定） | 插件界面 = GenUI 组件；试验分支的 11 节点树方案作废 |
| 2b | Lua 怎么产界面 | **B｜写表 + 前置库生成 DSL**（判 revise 后选定） | 作者写 table，前置库拼 DSL；**前置库随宿主发布、不编译进 `lua.wasm`** |
| 2c | 重渲染保状态与焦点 | **A｜宿主替插件保住输入值与焦点** | `updateSource` 前取 inputs、之后 `setInputs` 回填；`GenUiInteractions` 加 `requestFocus(id)` |
| 3 | 插件数据是否同步 | **A｜跟着设备走**，且每个插件一个「仅本机」开关（判 revise 后选定） | 复用 MCP 的 `localOnly` 三层机制；默认同步、逐个可退出 |
| 3b | 同步的默认值 | **A｜默认同步 + 每插件「仅本机」** | 新装插件默认同步；开关写入同一套 `readLocalOnlyKeys` / `setLocalOnly` |
| 2d | 前置库放哪 | **A｜序列化器编进 `lua.wasm`** | 实测 249 ms/次；乙案（常驻）实测 30 ms 但需改 ABI，用户选隔离优先 |
| 4+5 | 冻结清单与槽位 | **A｜16 个能力全开 + 11 槽位 + 三种形状** | 9 个示例能力上全部可行；页脚 44 px 预算随槽位一起定 |
| U1 | 插件列表样式 | **紧凑列表（rev3 定稿）** | 插件自带 `icon.svg`、一句话短描述、错误用 MCP 式单行 |
| U-Locale | 插件清单里的语言标签 | **按 tag/语言/脚本三级回退** | `zh-Hans-CN` 能匹配到 `zh`，不再把中文插件显示成英文 |
| U-Creator | 创造套件入口 | **本地工具开关**，不是页面 | 4 个工具 + 提示注入；关掉就不污染上下文 |
| U-Samples | 第一批样例 | **6 个 `cpl-` 样例** | 用量统计即原 token-ratio 的重做 |
| U-Panel | 面板页数 | **B｜管理页 + 面板页两页** | 行 → 面板，行尾 ⚙ → 管理 |
| U-Panel-Surface | 面板的表面 | **A｜宿主里的同一份页面**；桌面收窄到打开它的设置面板 | 页面不重载：`panelFrame` 是面板页量出来的矩形，宿主按它摆同一个 WebView；移动端仍铺满窗口 |
| U-Usage-1 | 统计口径 | **删额度、删「需关注」、峰谷用比例** | 面板只讲用了多少 token |
| U-Usage-2 | 数据来源 | **增量事件，不查库** | 生成结束推送用量，删消息不丢统计 |
| U-Usage-3 | 事件权限 | **两档**：基础档给用量+名称，内容档加正文（要 `chat.read`） | 名称算标签，基础档就给 |
| U-Usage-4 | 峰谷与账本 | **插件自己算峰谷；账本按天、留 90 天** | 宿主只给时间字段，不给 `peak` |
| U-Footer | 常驻 footer | **侧栏底部两行**：今日总量 / 峰谷+倒计时 | 桌面侧栏保持紧凑，不放比例 |
| U-Tone | GenUI 彩色文字 | **给 `Text` 加 `tone`** | 语义色与 `Badge` 同一套（success/warning/error/primary） |
| U-Consent | 安装同意 | **一次性同意 + 能力清单**，无小字说明 | 能力名复用详情页的 16 条；新增 1 条脚注 |
| U-Sync-1 | 同步范围 | **代码与数据都同步**；「仅本机」关整个插件 | 正因为默认全同步，才需要那个开关 |
| U-Sync-2 | 合并语义 | **逐文件 LWW + 按路径声明 union** | 账本按整条记录求并集；去重比全部字段；输出规范顺序 |
| U-Sync-3 | 接线 | **暂不接引擎**，核心独立可测 | 引擎按表行驱动，插件无表行；加表违反底线 1 |
| U-Sync-File-Clock | 逐文件的"谁更新"用什么当钟 | **A｜复用 `peerWorkspaceFileWins`（size+mtime）** | 逐文件 LWW，平局按内容哈希；被替换的文件进 `<plugin>/.superseded/`；时钟随包内 `.sync-stamps.json` 走 |
| U-Theme | 网页面板的颜色从哪来 | **A｜宿主注入 CSS 变量**（先判 revise，重开后选定） | 九个 `--cpl-*` 由宿主写进文档，取值 `ColorScheme` + `AppSemanticColors`；切主题一次 `evaluate` 重写，**不重载文档**；拉取式（`cuplivo.theme()`）不做 |
| U-Panel-Page | 面板的形态 | **乙｜插件自带 `ui/index.html`**（判 revise 后选定） | 宿主渲染 `panel.page` 的 GenUI 面板**不做**；没有 `ui` 的插件就没有面板（`hasPanel=false`，行不可点） |
| U-Workspace-Entry | 工作区的门开在哪儿 | **A｜行就是门**（先判 revise，修订后选定） | 插件行点一下直接进它自己的页面；声明 `workspace` 的整窗打开，只有面板的仍在设置里打开；齿轮＝管理页；不加"打开工作区"按钮 |
| U-Bubble | 插件能改气泡多深 | **B｜整份样式**（与我的推荐相反，用户选定） | 12 个字段全开、按 用户/助手/思考工具卡 三角色分别设；宿主只守一条底线：文字与背景的对比度不低于阈值，低于即拒绝并给可读原因 |
| U-Install-Entry | 插件安装的门开在哪 | **A｜标题栏「＋」**；修订为与技能页导入统一，并把 GitHub 导入放进这一版（A2） | 桌面三项菜单（从文件夹 / 导入 .zip / 从 GitHub）、移动两项；同名按更新处理；GitHub 只做公开仓库；稿 `rounds/u-install-entry-a2.html` |
| A11 | 插件工具进会话 | 实现轮 `clarity-mxpnm4af-14190f` 完成；2026-12-18 演示被否（`clarity-mxpx7bl8-110007`）：比分是画的、台词是编的 | 保留发布/执行/入口/开关；重开为 A11a/A11b |
| A11c-1 | 落子回传的边界 | **A｜`cuplivo.submit(result)`**，只作用于发起它的那次调用（判 revise：先查 id 语义） | 重开为 A11c-2 |
| A11c-2 | submit 的身份 | **A2｜地址=实例 callId，邀请=callId+轮次（落盘、答过失效）**；B2（页面带 callId 作查找键）被否 | `rounds/a11c-submit-a2.html`；宿主六步校验 |
| A11d | 一局一页 | **A｜一局一页**：实例=会话+插件，结果推给已打开的页面，一手一回合（`pendingUser`）；邀请放宽为“本会话的当前手”，跨会话/跨插件/非当前手仍拒 | `PluginRuntimeKey.conversation`；`window.cuplivoResult`；`main.js` 的 `pendingUser`；round `clarity-mxt5m87r-dc1773` |
| A11e | 插件工具审批 | **照 MCP**：每个工具一个「需要审批」，默认关；“助手级免审清单”与“子页”两稿作废 | `plugin_tool_approval_v1` 业务偏好键 + 同一份两段式判定（`authorizeOnce`）；round `a11e-approval-a5.html` |
| A11f | 回传：补写还是阻塞 | **B｜阻塞调用**。用户否掉 A（把一手补写进已结束的结果）：“写回 tool call 太抽象、不符合上下文进展” | `chat.submit` 整个删除（能力 18→17）；重开为 A11g/A11h/A11i |
| A11g | 阻塞调用的形状 | **作者声明 `wait: "user"`**（模型不能要求暂停）；快照只是打开页面用的，页面的回答就是工具结果；三个出口都是答案——回答、页面消失、停止生成 | `PluginToolReplies`；`cuplivo.reply`；`context().waiting`；`PluginWebClient.cancelWaitForInstance` |
| A11h | wait 与 play 要不要拆 | **A｜拆成两个工具**：`wait` 阻塞并只要用户那一手，`play` 立即返回自己的盘面；`pendingUser` 随之删除 | 两份 `plugin.json` 工具与卡；`main.js` 的 `MODEL`/`USER` 回合判定；`cpl-othello` 0.4.0 |
| A11i | 盘面在 wire 上的形状 | **A｜八行 `.BW`**（a1 左上），内部仍是 64 格；入口只收 8×8，旧 64 格文件读进来、写回新形状 | `rowsOf`/`boardFromRows`/`cellsOf`；页面与 `viewOf` 都读八行 |
| A11j | 终局要不要一张卡，落子要不要动画 | **A｜结算卡 + 按格更新 + 纯 CSS 动画**。不做「再来一局」按钮（叫醒模型是另一轮） | 页面按 64 个不变的格子重画；`drop`/`flip` 只落在本手变化的格子上；`flipped` 给出被翻的坐标；`cpl-othello` 0.4.2 |
| A11k | 四个出页面口怎么回收 | **A2｜一个所有者 + 引用归零才停**：`acquire/release(key, by)`，`by` = 侧栏 / 路由 / 设置面板 / 工作区 / `wait`；`assertNoOrphans` 把「池里有、pin 没有」变成可断言 | `PluginPages`；四条出口只转调；删会话 `releaseConversation`；等待调用自己拿一条 `wait` pin |
| U-WebView-Host | 插件页的宿主放在哪 | **A1｜页面内宿主**（两轮 clarity 后选定）：WebView 属于页面；从未显示过 = headless，首次显示只转换一次，之后用 Visibility/Offstage 或 keepAlive 拆装；删除 App 级覆盖层、1×1 隐藏页与 `panelFrame` | `plugin_page_engine.dart`、`plugin_page_engines.dart`、`plugin_page_view.dart`；稿 `rounds/u-webview-host-a.html`；解 #1169/#1170 |
| I-1164/#1166 | 插件页的路由与等待 | **A｜一页一个 key、一个 key 一次等待**（rev2 后选定）：路由按页面 key 持有并用 `popUntil` 回退，同一页面（插件+会话）第二次等待直接拒绝 | `plugin_pages.dart`、`plugin_wait_call.dart`；`plugin_web_client.dart` 的 `_acceptsContext`；稿 `rounds/i1164-a-one-page-one-wait.md` |
| I-1165 | 工具卡什么时候收起 | **B2｜只在调用进行中内联，结束后交给详情页**；估高由一条规则推导（reviewer 指出 +46 px 误差后重做） | `timeline_visibility.dart`；`chat_message_widget.dart`；`rounds/i1165-b2-collapsed-after-settle.md` |
| I-1167 | 被覆盖的插件旧副本去哪 | **A｜并入回收站**为一条 `pluginFolder` 条目，退役 `<plugins>/.trash/` 与「最近五次」 | `plugin_catalog.dart` 的 `_preserveCode`、`plugin_folder_policy.dart`、`recycle_service.dart`；`rounds/i1167-a-unify-into-bin.md` |
| I-1168 | 插件文件夹被删，同步为何不跟着删 | **B｜让「缺席」可读**：停掉行 digest 的抖动、两份清单一致才推进 checkpoint、`deleteBusinessRow` 补插件分支、blob 落地后重载页面 | `plugin_provider.dart`、`sync_engine.dart`、`main.dart` 的 reloader；`rounds/i1168-b-absence-readable.md` |
| I-1172 | 改一个已安装插件从哪儿开始 | **A｜从已装副本起草**（`plugin_new {from}`）：改草稿不审批，`plugin_try` 试跑，一次 `plugin_install` 重设基线 | `plugin_drafts.dart` 的 `seedFromInstalled`；`creator-tools.md` §4；`rounds/i1172-a-redraft.md` |
| #1187 | 会话槽位的命名、上下文与刷新 | **A｜侧栏底 + 输入框上/下**：三处会话槽位；`footer` 能力门；inputs 带当前会话 id/标题；切会话为新 surface；生成事件 evaluate 后才 bump；`cuplivo.ui.invalidate` 只标脏 | `chat-slots.md`；`rounds/i1187-conversation-slots.md`；`PluginSlotView/Strip/FooterSlot`；`PluginProvider/PluginWebClient`；ARB 文案 |
| #1187-A | 槽位刷新作用域 | **A｜按作用域分流**（clarity-myazmt1d-17d97c）：`contributes.slots[].scope` 取 `"conversation"`（默认）或 `"global"`；global 不收会话 id/标题、切会话不重渲染/不 loading；内置用量与 hello 样例改 global | `plugin_manifest.dart`、`plugin_summary.dart`、`plugin_provider.dart`、`plugin_footer_slot.dart`/`plugin_slot_strip.dart`；`chat-slots.md`；`rounds/i1187-conversation-slots.md` |
| Device-Name | 局域网配对里那台设备叫什么 | **A′｜本机取真名，hello 镜像给对端**（判 revise 后选定）：不做改名入口，对端名字用已有的重命名 | `sync_device_name.dart`、`sync_identity.dart` 的 heal、`sync_engine.dart` 的 `_refreshPeerName`；`design/device-name/` |
| Sync-Provider | provider 行的冲突，以及「被拒也算收下」 | **待定**：普查后重开（把本机运行状态搬出这一行 vs 按字段三方合并），用户「之后再考虑」 | `design/sync-provider-merge/` 的 a/b/b2/b3/b4 |
| Plugin-Page-Recovery | 插件页退后台后落入「有问题」 | **A′｜常驻刷新 + 前台恢复 + 错误态自动重建一次**（判 revise 后选定，`clarity-mydaf3vq-20823a`）：标准主题刷新按钮，加载只转圈，失败只显示加粗「有问题」；每次回到前台的终局失败只自动试一次 | `plugin_panel_page.dart`、`plugin_page_view.dart`、`plugin_pages.dart`、`plugin_page_engines.dart`；稿 `rounds/plugin-page-refresh-a2.html`；对应测试 |

## 轮 1｜沙箱后端取「真 WASM」，引擎 = wasd

- 选项（我先给的）：A `wasm_run` + 自建 `lua.wasm`；B `lua_dart`（native FFI）先跑闭环。
- 结论：**A 的方向，换引擎**。用户指向试验分支
  `D:\Projects\.worktrees\089wkfcf\cuplivo-feat-exp-plugin`（`feat/exp-plugin`），
  那里已经在 Windows 上跑通，并且测出了性能结论。
- 为什么这推翻了 A 的代价表：`wasd` 是**纯 Dart** 的 WebAssembly 运行时，
  所以 A 卡片上列的四项代价里，三项不存在——
  - 没有原生二进制：Android/macOS/Linux/Windows/iOS 都不加体积；
  - 没有 build hook 下载：`pub get` 不联网拉运行时；
  - web 端同样能跑（同一份 Dart 代码）。
  剩下的唯一代价是**解释器速度**，而这正是试验分支量过的。
- 实测（AOT，`dart compile exe`，试验分支记录）：
  - `lua.wasm` 580 381 B；实例化 14–22 ms；`_initialize` 0.003 ms；
  - 一次 dispatch 固定成本 ≈ **70 ms**（1 行脚本 72–84 ms，14 行 107–124 ms）；
  - 同步 `host_call` +11–15 ms；异步 +75–90 ms；
  - `for i=1,1e6` 19.8–21.6 s；纯 Lua JSON 500 行往返 540–600 ms；
  - 死循环 `while true do end`：`Isolate.kill` 62 ms 返回、764 ms 结束；
  - **JIT（`dart run`）每次 dispatch 3.2–5.9 s**——所以「只要不是 debug 构建就满足要求」。
- 因此新增一条不变量：**运行时性能只在 AOT 下成立**；debug 构建的卡顿不是缺陷，
  CI 不得把性能基准跑在 debug 上。
- 被否掉的：`wasm_run`（+2.6~9.9 MB/平台、构建期从 GitHub Releases 下载、
  web 无执行预算）；`lua_dart`（native FFI，没有 WASM 沙箱，与 issue 原文不符）。
  两者都不再评估。

### 轮 1 复测（本机，AOT）

试验分支的 70 ms 是另一台机器的数字。我在本机用一次性探针复测（`runtime-measurements.md`）：

- ABI 完全正确（`panel_state` / `list_tools` / `call_tool` 都返回预期 JSON）；
- 新实例首次 dispatch **≈145 ms**，加 isolate 与实例化后按 **160–200 ms** 预算；
- 同一实例累计十几次后退化到 ~290 ms——**反过来证明"一次 dispatch 一个 isolate"是对的**；
- **前置库大小被证伪为瓶颈**：带 5.7 KB 前置库与 1 行脚本同档，R2b 的设计可保留；
- JIT 下 9–11 s 一次，I10 必须保留。

后果：目标书 I10 与伪代码里的成本数字、事件节流（≥1 s → ≥2 s）全部按实测改过。

## 轮 1 附录｜试验分支带来的既成事实

读代码得到，不是转述：分支上有可运行的实现，本文件后续所有轮次以它为起点，
不再从零设计。

- **运行时**：`lib/core/services/plugins/plugin_runtime.dart`（265 行）——
  一次 dispatch 一个 isolate，`wasd` 实例化 `lua.wasm`，WASI 桩内联，
  `cuplivo.host_call` 走 RPC，内存越界有检查，超时 `Isolate.kill`。
- **Lua 侧**：`.scratch/lua-authoring-spike/lua/bootstrap.lua`（311 行）——
  自带 JSON 编解码、沙箱环境（无 io/os/package/debug）、
  `cuplivo.{log,http,store,ui.footer,providers,usage,clock}`、
  dispatch 四个 op：`panel_state` / `call_tool` / `list_tools` / `on_tick`。
- **构建**：`.scratch/lua-authoring-spike/build.ps1` 可复现（wasi-sdk 25.0，
  `-mllvm -wasm-enable-sjlj`，只编 core + base/string/table/math/utf8/coroutine）。
- **宿主能力**：manifest 校验、能力冻结、`PluginDataStore`、
  11 节点面板渲染器、工具发布名 `plg__<id>__<tool>`、workspace WebView 隔离、
  `providers.list/balance`、`usage.summary`（密钥不进沙箱）。
- **试验分支自己写的交接书**列出了要替换的部分：拆 `PluginService`（>1000 行）、
  去掉宿主里的插件 id、把 `Timer.periodic` 换成真后台、面板别做第二套 schema。

## 轮 2｜插件界面统一到消息 GenUI

- 选项（我给的）：A 保留试验分支的 11 节点原生树；B 统一到消息 GenUI 的 21 个组件。
- 结论：**B**。用户第一次判 revise，明确"更倾向于这个方案"。
- 理由：一套词汇、一套主题，插件白拿图表与数据表；`UiCatalog.version` 不变时加组件是加法，
  旧消息照旧解析。
- 我上一轮写的一条代价被用户当场纠正：**"输入框/表单/滑块在槽位里没意义"是错的**。
  它们的意义是"攒一组值、一次提交"——`Ask` 会把 `read.inputs` 一起交给插件。
  这条写进了修订轮 §4，并在 `follow-ups.md` §2 留下 `onChange` 的接缝。

## 轮 2b｜作者写表，前置库生成源

- 选项（我给的修订）：一 直接产 DSL 字符串；二 写表 + 序列化器生成。
- 结论：**二**。用户再判 revise，选定它，并要求两件事：
  1. 回答"重渲染能不能不丢焦点"（→ 轮 2c）；
  2. 把后续工作与接缝写成文档（→ `follow-ups.md`）。
- 关键设计改动（相对我最初的方案二）：**序列化器不编译进 `lua.wasm`**，
  而是作为随宿主发布的 Lua 前置库。否则"加一个 GenUI 组件"就变成"重编内核 + 升 ABI +
  换资产 sha"，那是长期的坑。
- 理由：样例里真会出现循环生成的列表（生词本、面板），写表比拼字符串干净一个量级。

## 轮 2c｜重渲染由宿主替插件保状态与焦点

- 触发：我在代码里查实两件事——源一变就 `_epoch++`（节点 key 含 epoch，元素重建），
  且 `_state = UiSurfaceState.normalize(parsed.program)` 没把旧输入值传进去。
  合起来就是：页脚放个开关，宿主每 60 秒 invalidate 一次，开关每分钟弹回去一次。
- 选项：A 宿主回填 + 按 id 恢复焦点；B 每次当新面，插件自己从 store 读回。
- 结论：**A**。
- 落下的东西：
  - 状态：`updateSource` 前取 `controller.state.inputs`，之后用**新 token** 调
    `setInputs` 回填（新文档里已删掉的输入捕获忽略）；
  - 焦点：`GenUiInteractions` 内部已有按 id 的焦点注册表（`registerFocus`），
    加一个公开的 `requestFocus(id)`（约 10 行），宿主记住重渲染前的焦点 id；
  - 前提：交互节点 id 稳定——由前置库保证（作者写的 `id` 优先，否则路径派生）。
- 被否掉的：B（把宿主该做的事摊派给每个插件作者；写错的插件看起来像功能 bug）。

## 轮 2d｜改成乙：每插件一个常驻运行时

- 背景：轮 2b 定的"前置库随每次 dispatch 送"被实测推翻（每次多付 233 ms）。
- 选项：甲 每次 dispatch 新建 Lua 状态（序列化器编进内核）；乙 常驻运行时，只加载一次。
- **第一次结论是甲**（用户按"隔离优先"选的）。随后补测乙：
  首次 218 ms、稳态 **≈95 ms（6 节点）**（前 50 次约 33 ms），连续 10 次无退化，插件报错也不毁状态。
- **用户改判：先做乙，甲以后再考虑。** 记录这次反复，因为它同时改了三处设计：
  1. **失败隔离的粒度变了**：从"一次 dispatch 一个 isolate"改成"**每插件一个常驻 isolate**，
     超时即杀、下次调用重建"。插件之间仍然互不影响，但同一插件两次调用共享内存。
  2. **插件语义变正常了**：甲案下模块级变量每次调用都被销毁——`local cache = {}`、
     一个"专注计时"的协程、任何内存态都活不过一次调用。乙案下 Lua 就是 Lua。
  3. **序列化器不必再拆表**：没有逐次成本，组件名表直接编进内核；
     加一个 GenUI 组件要重编 `lua.wasm`（一条命令 + 一条守卫测试比对 catalog）。
- 代价：常驻 isolate 的生命周期（空闲回收、进后台、卸载、超时后重建）、每插件一份内存；
  另外**实例跑久了会从 33 ms 掉到 95 ms 一档**（实测；不是 GC、不是 Lua 状态，换实例才回到快档），
  所以要按调用次数回收 isolate。
- 落地：`bridge.c` 静态持有 `lua_State`（硬错误才丢弃重建）+ 新增 `op:'load'`；
  序列化器仍编进 `bootstrap.lua`（内核 580 957 → 587 092 B）；构建配方入仓
  （`wasi-sdk 25.0` + `bridge.c` + `bootstrap.lua` + `build.ps1`）。
- 留门：甲是"调用后关掉状态"，与乙只差 `bridge.c` 的几行，随时可以切回。

## 轮 U3｜页脚落位

- 结论：**A｜输入框正上方**。页脚属于"底部工具区"，讲的是这轮对话的状态。
- 预算沿用冻结：44 px 高、行内组件（Text/Badge/Progress/Metric 紧凑态），错误态单行。
- B（贴屏幕底）不采用：与手势条/安全区挤，键盘弹起时要额外处理。

## 轮 U-Creator｜插件创造：本地工具里的一个开关

- 第一版画错了：我画成"设置里的入口 + 专属对话"，被否——"是作为本地工具的一个入口，开启之后提供提示词注入
  + 插件管理工具，关闭时不污染上下文，实现对主体的完全复用"。
- 第二版又两处不实：单独分组（"没必要单独分出来"）、自造授权卡（"有这种基建吗？用户不在这个会话怎么办？"）。
- **定稿 A（rev3）**：本地工具列表里一行；输入框工具箱是另一个入口；`plugin_install` 走既有 `ToolApprovalService`，
  权限与 √ / × 渲染在工具卡的展开态；`plugin_try` 的返回值是宿主拍平后的一行文本，不在聊天里渲染 GenUI。

## 轮 U1｜插件列表：紧凑列表

- 选项：A 紧凑列表（一行一个）vs B 卡片分组。
- 结论：**A**，两轮 revise 后定稿。
- 第一轮 revise 的九条：描述改成 skill 那种一句话；错误行改成 MCP 服务器卡片的单行样式
  （警告图标 + 一句 + 详情）；四条文案重写；**样例名是跳棋不是五子棋**（`cpl-chinese-checkers`）。
- 第二轮 revise 的两条：**图标不由宿主打包**——清单的 `icon` 改成插件自带的相对 `.svg`
  （`flutter_svg` 渲染，没有就画通用方块）；小手机描述改成「AI 的小手机」。
- 落进代码的三件事：清单 `description` 必填且 ≤80 字符（并有测试）；`icon` 必须是安全相对 `.svg`；
  Creator Mode 的提示词里加了"description 要短"的正例反例。

## 轮 6b｜v1 发六个内置插件

- 结论：**A 通过**——`cpl-hello`、`cpl-token-ratio`、`cpl-new-words`、`cpl-abyss`、
  `cpl-chinese-checkers`、`cpl-mini-phone`；接口在 P1 全部开到位（16 个能力），示例只是第一批用户。
- `cpl-mini-phone` 的形态**确认**：按 `jiuyi777/xiao-shouji` 那种虚拟手机做
  （桌面/锁屏/通知中心 + 聊天/角色卡/日记），不是"只要一个手机形状的页面"。
- 押后到 v1.1：`cpl-personal-track`、`cpl-pyrun`、`cpl-qqbot`——押后的是示例，不是接口。
- 用户附带要求：**UI 轮必须覆盖所有用户可见部分**（见 `ui-inventory.md`）。

## 轮 6｜阅读模式：留在宿主，不做成插件

- 线索：用户提示"有个 `archive/v3.2.1` 的分支"。确实存在
  `origin/archive/v3.2.1:lib/features/chat/pages/reading_mode_page.dart`。
- 读源码得到的事实：它是**独立全屏页面**（AppBar 带返回/复制/字号 −＋），字号 14–24 步长 2
  默认 18 且持久化在 `reader_font_size_v1`；正文把系统缩放乘以 `字号/18`、行高 1.75、
  内容限宽 720、居中；正文用 `MarkdownWithCodeHighlight` 渲染与气泡同一份"去思考"内容。
- 选项：A 留在宿主并移植该页；B 用 `panel.page` + GenUI 近似；C 用 workspace WebView 复刻。
- 结论：**A**（用户选）。
- 理由：全屏路由、AppBar 字号控件、720 限宽与 1.75 行高都不是 `chat.message.actions` 能表达的；
  做成插件仿制品只会降低体验。
- 后果：`cpl-reading-mode` **不再占插件示例名额**；示例位置让给更能压接口的插件
  （见 `r6b-v1-builtin-plugins.md`）。

## 轮 4+5｜冻结清单与槽位契约

- 选项：A 能力一次开到底（16 个，9 个示例全能落地）；B 先 14 个，砍掉 `chat.write` 与 `theme`。
- 结论：**A**。
- 冻结的东西：
  - 清单只加 `contributes`（`slots` / `actions` / `refresh`）、`prompt`、`theme` 三个字段；
  - **能力 16 个**：原有 10 个 + `chat.read` / `chat.write` / `events` / `notify` / `secrets` / `theme`；
  - **槽位 11 个**，三种返回形状（GenUI 源 / 动作列表 / Web 页）；
  - 动作表静态声明在清单里，菜单不用叫醒插件就能组装；
  - 页脚高度预算 44 px（行内组件），`Metric` 这类卡片不往里放。
- 影响：可玩性按 issue 的口径保住——`cpl-qqbot`（需要 `chat.write`）与 `cpl-abyss`（需要 `theme`）
  都能在首发范围里竞争名额，不用等下一个 api 版本。

## 轮 3 之前：一个已核实的硬约束

Kelivo 兼容归档是 `chatbox-backup` 格式（`BackupArchiveFormat`，当前格式 4），
资产根是 `upload/images/avatars/fonts/skills/workspaces/sessions` + `database/kelivo.db`。
**加一个 `plugins` 根就是给 Kelivo 看见未知条目**，违反 B1。
所以插件数据**永远不进归档**；能不能跨设备，只能走同步协议。

## 轮 3｜插件数据跟着设备走，但可逐个退出

- 选项：A 新增一个同步 family，目录与数据都跟着设备走；B 纯本地，插件自己导出。
- 结论：**A**，但用户判 revise：要一个「有些插件只想装在电脑上」的开关，
  并提示"效仿 MCP stdio 服务器的不同步开关原则"。
- 查证：仓里已有这套机制，三层——
  - `sync_store.dart` 的 `readLocalOnlyKeys` / `mutateLocalOnlyKeys`（持久集合）；
  - `SyncHello.localOnly` + `sync_engine` 两边取并集（对端不会把缺失当删除）；
  - `mcp_local_only_form.dart` + 编辑页开关（`mcpServerEditSheetLocalOnlyLabel` = 仅本机）。
- 落下的东西：插件照抄这三层，键用 `syncBusinessKey('plugin', id)`；
  `kSyncFamilies` 加一条（`wireKey: 'plugins'`），目录走 blob 平面（对齐 `kindSkillDir`）。

## 轮 3b｜默认同步，逐插件可退出

- 选项：A 默认同步 + 每个插件一个「仅本机」开关；B 默认仅本机 + 逐个打开同步。
- 结论：**A**。
- 理由：用户已经为 MCP 服务器理解过一次这个开关，插件沿用同一套语义就不会多出一条要背的规则；
  而 issue 第 4 条要的同步基建，默认关着等于没做。
- 被否掉的：B（同一台设备上两套默认值；多数用户不会逐个打开，同步等于不存在）。
- 诚实边界：**「仅本机」是"以后不传"，不是"撤回"**——对端已有的副本不会因此消失，
  界面上要说清楚。

## 轮 2d 之前：一次复测推翻了我自己的结论

我在轮 2b 的卡片上写"前置库大小不是瓶颈"，那是**被同一实例的退化污染**的错误读数。
干净对照（每次全新实例、各两轮）：单行脚本 143/146 ms；同一棵树 + 5.3 KB 前置库
378/379 ms。**前置库每次多付 ≈233 ms**，比单次成本还高。
所以"前置库随每次 dispatch 送进去"不能保留，需要重开一轮（R2d）。

## 轮 U-Usage｜用量统计从"查库"改成"增量事件"

第一版我提的是"插件查询宿主聚合"（`usage.query`），被否掉：

> 如果只是复刻统计查询的话是毫无必要的，因为本身现在已经有一套统计系统。
> 我们要解决的是已有统计系统与数据库现查强绑定的问题，删除消息后统计数据就没了。

于是口径变成：宿主在**每次生成结束**把那一轮的用量推给插件，插件自己留账本；消息删了账本还在。
连带定下的四件事：

- **两档事件**：基础档给用量 + 供应商/模型/助手名/会话标题；内容档再给正文，要 `chat.read`。
- **名称算标签不算内容**：否则统计页只能显示 `会话 c3d4`，没法用。
- **峰谷由插件自己算**（宿主给 `clock` 的时间字段，不给 `peak`），避免宿主与某个供应商计费规则耦合。
- **账本按天一个文件，保留 90 天**。

## 轮 U-Footer｜常驻 footer 放侧栏底部

原定在输入框上方（U3-A），改为**助手/话题栏底部**，两行：

> #1187 方案 A 之后：三处分别是侧栏底部（`sidebar.footer`）、输入框上方
> （`composer.header`）与输入框下方（`composer.footer`）；本轮的侧栏底部形态与
> 两行内容仍是 `sidebar.footer` 的默认样例，U3 的“二选一”作废。

```
今日 16.2M tokens
峰价 · 2h 14m 后切换
```

桌面侧保持紧凑：**不放比例**，比例只在面板里看。行内三段比例改两行式
（大字彩色数字 + 同色文字标签，不用色块），标签与数字上下对齐。

## 轮 U-Tone｜GenUI 的彩色文字

`Text` 原本只有 `text` 与 `variant`，没有颜色，而 footer 与面板都要给数字上色。
结论：**给 `Text` 加 `tone`**，取值复用主题里已有的语义色
（`success` / `warning` / `error` / `primary`），组件总数仍是 21。

写实现时踩到一处：我先把取值写成 `danger`，而主题里的名字是 `error`——
目录里写错的枚举值不会报错，只会在渲染时静默退回默认色，靠测试才看见。

## 轮 U-Sync｜同步口径与两次被测试纠正的语义

口径（用户四次纠正后定稿）：

- **代码也同步**。我原本写"代码不同步"，被明确否掉：正因为默认全同步，
  才需要那个逐插件关闭的开关。
- **union 去重比全部字段**，不是只比 `recordKey`——按 key 比会拿旧值盖新值。
- **合并按路径声明**（`sync.merge: [{path, mode, recordKey}]`），默认 LWW，
  否则以后加路径又要改 schema。
- **union 的输出必须规范排序**：这是测试逼出来的。两台设备各自把本地记录放前面，
  合并后集合相同、字节不同 → 哈希不同 → 会**永远重发**。
  合并结果必须是记录集合的纯函数。

还有一处被证伪推翻的实现：我最初照技能包的形状做"整目录换入"，
测试 `the enclosing device keeps its newer copy when the peer is older` 立刻失败——
整目录换入会把对端更旧的副本盖上去。LWW 必须**逐文件**判定。

## U-Sync-Wiring — 插件的同步接线

**已定**（2026-11-30）：

- 插件是一种新的业务实体 kind，落在既有的通用文档表 `extension_entity_rows`
  （`extensionKind: 'plugin'`），**不改 schema**。
- 一个 `plugins` family 在业务面上，`payload` 是它的 blob 列；blob kind 是新
  的 `plugin-dir`，整目录一个 zip（同技能），`data/` 的合并规则在包内声明。
- **备份按目标分档**：cuplivo 目标的存档带上插件行与文件夹；kelivo 目标丢掉它
  们（`unreadableKindDispositions` 记录用户损失什么），这正是 `BackupTarget`
  既有的行为。
- 「写行」与「推包」是两件事：行在安装/卸载时立即写入或删除，包由同步周期携带，
  不新增"立即同步"通道。
- 每插件**「仅本机」**：沿用 MCP 的 `syncBusinessKey('plugin', id)` 机制，语义是
  "对端看不到"，不是"删掉"。
- 协议版本 11 → 12：payload 多了一个 `pluginHashes` 字段，两端一起升级。

## U-Versioning — 插件版本与更新

**已定**（2026-11-30）：

- 安装时写 `.install.json`：来源、版本、**代码文件**的摘要（`data/` 与点文件不算）。
- 有新版 = 随应用打包的版本严格大于已安装版本（按点分段数字比较）。导入同 id 的 zip 走同一套。
- **全有或全无**：更新就是把代码文件换成新版；用户改过的副本整体进回收站（一条 `pluginFolder` 条目，
  `#1167` 之前是 `<plugins>/.trash/<id>-<时间戳>/`），`data/` 原地保留。不做逐文件三方合并——
  低频场景不值得那套复杂度。回收站写不进去时更新中止，不会静默删掉用户的副本。
- 列表行只有一个「更新」按钮，**没有"你改过"的特殊标记**；只有当确有新版、且确实被改过时，
  点下去才弹确认对话框。
- 不做自动更新，不做 changelog 展示。

## U-Runtime-WebView — 运行时从 Lua+WASM 转向 WebView+JS

**已定**（2026-12-01，用户拍板）：

- 结论是**推翻运行时**，不是推翻插件系统。清单、能力门控、GenUI、槽位、存储、同步、
  安装/更新、模型角色都不认识 Lua，一行不改。
- 起因是测量，不是口味。`test/perf/plugin_dispatch_bench.dart`（`flutter test`，JIT）：

  | 场景 | 每插件首次 | 稳态每次 |
  |---|---|---|
  | 一行文本 | 28.8 s | 1.99 s |
  | 页脚两行（200 次循环） | 24.5 s | 3.22 s |
  | 页脚 + 一次 `store` 往返 | 24.6 s | 5.79 s |

  200 次循环换来 1.2 s，即**单次 Lua 迭代 ≈ 6 ms**——比原生慢约 10⁴ 倍。2 s 的地板
  是每次派发固定的 Lua 侧工作（解 JSON、建 genui 表、编码）在这个倍率下的价格，
  与插件内容无关；隔离消息与 JSON 编解码是微秒级，不是元凶。
- **一插件一 WebView**（用户定）。不共享 iframe 树：共享的话一个 `while(true)` 或一次
  OOM 会带走所有插件，且没有可杀的 isolate。
- **Linux 移出插件支持**（用户定：约 300 安卓用户，≤1 Linux 用户）。不为它背 CEF 的
  百兆体积，也不写 WebKitGTK 平台通道。
- **Lua 彻底停维护**：现状在 `backup/plugins-lua-03056757f` 分支上留档，之后不再改。
- 待定（各自单独过目）：桥接协议（消息形状、一次调用几次往返、批处理）、清单如何表达
  `runtime: "js"` 与入口、离线/无网 WebView 的资源加载方式、卸载与更新如何回收 WebView、
  以及两个已发布样例的 JS 重写。

## U-WebView-Instances — 一个插件一份 WebView，一份文档

**已定**（2026-12-01）：一插件一份 WebView；文档只加载一次，槽位时不可见、面板时显示
（可见性变，文档不变）。那份文档就是插件自己的 `ui/index.html`（没有面板的插件用宿主空白壳），
不用"宿主壳 + iframe"——后者把一个 `store` 变成两跳，还让插件作者要记两套上下文。

## U-Runtime-Pool — 常驻几份，谁来回收

**已定**（2026-12-01）：照抄本仓库自带浏览器的策略，数字也一样——
`BrowserService.liveViewLimit`：桌面 6、移动 3；到上限时淘汰**最久未被钉住**的一份；
全部卸载后 30 分钟静置才整体释放；退到后台只隐藏不销毁。

与浏览器唯一不同的映射：**槽位运行时的 WebView 永远不可见**（槽位返回 GenUI，由 Flutter 画），
所以"可见即钉住"会钉住全部；插件的钉住条件是"面板打开"或"有一次渲染在飞"。
全部都被钉住时拒绝新增，而不是突破上限。

## U-Web-Client — 宿主只剩一层

**已定**（2026-12-01）：`PluginWebClient` 拥有池、为每个插件合成一份文档、向它要渲染；
`PluginWebHost` 是唯一知道"某个插件有一份页面"的地方，挂在 `main.dart` 的应用外壳上，
页面在 `IgnorePointer` 里占一个像素。

文档合成的规则进测试：有 `ui/index.html` 就在那份页面里跑（入口脚本注入到 `</body>` 前），
页面自己已经引了入口就不再注入第二次（两次求值会让插件的每个顶层绑定翻倍），
没有页面的插件给一份最小壳。

## U-WebView-Sandbox — 沙箱：CSP 随文档走，能力决定出口

**已定**（2026-12-01）：`connect-src` 由清单的 `http.allow` 决定，能力决定是否开网：

| 清单 | `connect-src` |
|---|---|
| 没有 `http` 能力 | `'none'` |
| 有 `http` 能力、没写 `allow` | `*`（要能力就是要网络，空列表不是更窄的请求） |
| 有 `http.allow` | 原样照填 |

`http.allow` 接受 `host`、`*.host`、`https:`、`*`（C2：能放行尽量放行）。宿主替作者补两件事：
裸主机补 `https://`（无 scheme 的主机在 `loadData` 文档里永远配不上），
`*.example.com` 同时放行 `example.com`（CSP 只匹配子域，而作者的意思是"我的供应商"）。

`script-src` 用**哈希**而不是 `'unsafe-inline'`：文档由宿主合成，需要跑的每个内联脚本都有摘要；
运行期注入的内容（比如模型回复被当 HTML 渲染）没有摘要，不会执行。

`style-src 'unsafe-inline'` 保留：样式不能外传，而且每个样例面板都是 `<style>`。

## U-WebView-Sandbox — 引擎设置与文档形状

**已定**（2026-12-01）：入口**内联**进文档，因此 `allowFileAccess` 可以关掉——
页面读不到自己文件夹以外的任何东西（包括另一个插件的数据）。
`allowContentAccess`、`allowFileAccessFromFileURLs`、`allowUniversalAccessFromFileURLs`、
`geolocationEnabled`、`javaScriptCanOpenWindowsAutomatically`、`supportMultipleWindows`
全关；`shouldOverrideUrlLoading` 一律 CANCEL。
代价：v1 插件必须是单文件（三个样例都是），额外 `.js` 尚不支持；页面里的
`<script src=…>` 在合成时被删掉，而不是留着静默失败。

## U-Device-Run — Windows 页脚跑通（2026-12-01）

**已验**：release 构建 + 装 `cpl-hello` / `cpl-token-ratio` 后，页脚显示

```
Hello from a plugin · drawn 2 times
今日 0 tokens · 谷价 · 10h 3m 后切换
```

两条合起来证明：文档合成 → CSP（内联脚本按哈希放行）→ JS 求值 → 桥往返 →
能力门控（`store`、`clock`）→ GenUI 文本 → Flutter 渲染，整条链路在真引擎上通。
`drawn 2 times` 说明存储真的落盘读回；倒计时说明北京时间字段被正确消费。

**未验**：性能数字（用户只说了"达标"）、沙箱的拦截侧（CSP 挡 `fetch`、导航 CANCEL）、
面板（那次构建不含）、Android/iOS/macOS。

## U-Perf — JS 与 Lua 同表并列（2026-12-01）

同一台机器、同为 debug 构建、同一套测法：

| 指标 | Lua + WASM | WebView + JS |
|---|---|---|
| 首次渲染 | 24–29 s | 592 / 712 / 742 ms |
| 稳态单次渲染 | 1.99 s | 中位 2–5 ms（1–13，n=10） |
| 单次脚本迭代 | ≈ 6 ms | 不适用 |

`integration_test/plugin_web_render_test.dart` 自己打印这三行，所以复测是一个命令，
不是一段记忆。不能引用的范围写在 `rounds/perf-webview-2026-12-01.md` 里：debug 构建、
只在 Windows、只有一个插件、不含冷启动。

## U-Merge-Ready — 四项阻塞的关闭证据（2026-12-02）

| 阻塞 | 证据 |
|---|---|
| Android 跑一次 | 模拟器 API 36：渲染 / 沙箱 / 面板三个集成测试绿；界面上走完 插件列表 → 授权卡 → 页脚 `Hello from a plugin · drawn 1 times` |
| 沙箱的拦截侧 | 恶意插件五项全被拦（`fetch`、`WebSocket`、`file://`、导航、未授权内联脚本），对照组 `data:` 图片照常加载；Windows 与 Android 各一次，引擎自己的 console 也留下 `Refused to …` |
| 面板不重载 | `loads=1` 前后不变（Windows + Android） |
| 四道闸门 | analyze 干净、插件测试 147、l10n 0 pending、格式干净；全量 15,128 通过，3 条 sync 时序 flake 单独重跑 199 全过 |

仍开着的都不是阻塞：release 性能数字、iOS/macOS、多文件插件、宿主侧 `http` 转发。

## U-Sync-File-Clock — 采纳 A：复用 mtime 逐文件判定（2026-12-02）

评审 #1 修好，落在 `PluginDirectorySync`：逐文件 LWW，钟是文件自己的 mtime，
规则与 `sync_merge.dart` 的 `peerWorkspaceFileWins` 同源（同一毫秒按内容哈希定，
两端算出的结论相同）。被替换的文件进 `<plugin>/.superseded/`。

两条实现教训写进代码也写进这里：

- **zip 的 DOS 日期字段不能当钟**：本机实测跨时区往返差 8 小时，会让每个对端副本
  都显得更旧，LWW 于是永久偏在本地一侧。时钟改为包内 `.sync-stamps.json`。
- **粒度问题早在 U-Sync-2 定过**（`decisions.md:29`、`:294`），这一轮只该定"用什么当钟"。
  我第一版问了错误的粒度问题，还编了个记录里没有的 `rev` 计数器——翻记录之后才对齐。

## U-Theme — 网页面板的颜色由宿主注入（2026-12-10）

**已定**：**A｜推**。宿主在合成文档时写入 `:root{--cpl-bg/--cpl-card/--cpl-fg/--cpl-sec/--cpl-line/--cpl-ok/--cpl-warn/--cpl-error/--cpl-primary}`，
值取自 `ColorScheme`，语义色优先取 `AppSemanticColors`（与 GenUI 的 `tone` 同一套色）。用户切主题时宿主用**一次 `evaluate` 重写那个
`<style id="cpl-theme">` 块**，文档不重载——这是 U-Panel-Surface 的底线，测试钉住"换主题后 `documents` 仍是 1"。

- 为什么不是 B（`cuplivo.theme()` 拉取）：每个作者都要写一段读取与套用，主题切换还得再来一层约定；
  A 让作者只写 `var()`，深浅色自动跟随。
- 九个值是一张表（`PluginSandbox.themeVariables`），加第十个只能改那张表，测试钉住键集合。
- 落地：`c1b5f3770`；两态对比稿 `rounds/u-theme-bridge-a.html`。

## U-Panel-Page — 面板是插件自带的一页（2026-12-10）

**已定**：**乙｜插件自带 `ui/index.html`**。用户原话："一般来说，用户需要插件了，还是自由度更高一点好。"

- 推翻了我推荐的甲（宿主渲染 `panel.page` 的 GenUI）。**GenUI 面板不做**：没有 `ui` 的插件清单一律 `hasPanel=false`，列表行不可点。
- 代价被接受：配色、字号、深浅色要作者自己写一遍；缓解手段是 U-Theme 的九个变量。
- 连带约束：**一个插件只能有一种面板**。`cpl-new-words` 因此删掉了 `panelSurface()` 那份 GenUI 复习列表，
  只留网页——两份真相是"改了一边没改另一边"的源头。
- 落地：`76ce80f20`；两态对比稿 `rounds/u-c2-review-panel-a.html`（甲）与 `-b.html`（乙）。

## 经验：样例资产要过两道（2026-12-10 追加）
`cpl-new-words` 的 `ui/index.html` 进了文件夹却没进包、也没进安装清单，表现是"更新被拒、面板空白"。
两道都要过：`pubspec.yaml` 列目录（Flutter 不递归）与 `builtin/index.json` 的 `files`（安装只复制列出的）。
守卫测试在 `plugin_builtin_samples_test`，两道各有断言；出处 `2c19d53ce`。

## U-Bubble — 插件能改气泡的整份样式（2026-12-10）

**已定**：**B｜整份样式**。用户选 B，推翻了我推荐的 A（只给六个方向）；取向与 U-Panel-Page 同一条——要自由度。

- 事实基础：`ChatBubbleStyleOverrides` 正好 12 个字段（背景/边框/文字 × 深浅 = 6 个颜色；边框宽、边框不透明度、圆角；毛玻璃模糊、毛玻璃不透明度、实心不透明度），
  宿主已经按 用户 / 助手 / 思考工具卡 三个角色分别存（`settings_provider.dart:3490-3492` 的 `chatBubbleStyleOverridesFor`），所以"按角色分别设"不需要新存储。
- 唯一的底线：**文字与背景的对比度不低于阈值**，低于就拒绝该次提交并给出可读原因。阈值取多少要在实现里写死并有测试。
- 多插件：同一字段只能有一个值，按**启用顺序后者覆盖前者**；B 的字段按角色分开后，一屏可能由两个插件拼出来——这是 B 的已知风险，不假装解决。
- 恢复：不是"存盘再撤销"，而是每帧从**当前启用的插件集合**重算；禁用/卸载即恢复。
- 现状：`manifest.themeTokens` 只被解析、`theme.tokens` 仍是 `_todo`（`plugin_capability_gate.dart:202`），所以这是"从零接线"，不是改现有行为。
- 对比稿：`rounds/u-theme-bubble-a.html`（A）与 `-b.html`（B）。

## U-Workspace-Entry — 行就是门（2026-12-10）

**已定**：**A｜行内入口**，且修订为**没有按钮**。用户在第一稿上的批注是"点击后不就自动进入 HTML 吗"——对，按钮只是把已有的手势又说了一遍。

- 行 = 进入：声明了 `workspace` 的插件整窗打开自己的页面；只有面板的（`用量与峰谷`）仍在设置面板里展开。区别只在矩形，文档是同一份（U-Panel-Surface）。
- 齿轮 = 管理页，与今天一致。没有页面的插件（`cpl-abyss`）行点了不进来，也没有替身按钮。
- 同一时刻只有一个工作区；退出后再点另一个即换过去，不做多窗、不做 tab。
- 退出：桌面标题栏返回/关闭；移动端返回键或左缘右滑，都只"关掉"，文档不销毁。
- 否决 B（左侧导航单开一项）：导航栏刚收到底部是为了精简，B 会把它重新撑起来，且没装工作区插件时是个空列表。
- 对比稿：`rounds/u-workspace-entry-a.html`（原 A）、`-b.html`（B）、`-a2.html`（修订版，已选）。

## U-Install-Entry — 安装的门开在标题栏的「＋」（2026-12-11）

**已定**：**A｜标题栏「＋」**。第一轮在「＋」与「列表顶部常驻导入卡 + 桌面拖放」之间选了 A；用户批注要**与技能页的导入统一**，并把 **GitHub 导入放进这一版**，修订稿 A2 通过。

- 入口：移动 AppBar 右侧、桌面「插件」标题行右侧同一个「＋」，点开菜单。桌面三项：从文件夹 / 导入 .zip / 从 GitHub；移动两项：.zip / GitHub（手机没有选文件夹）。与技能页同一个语汇（`SkillsImportPlusButton` 那套「＋ → 菜单 → 表单」），用户不用学第二遍。
- **为什么不是空态引导**：内置样例永远占着「内置 · 可安装」一组，`PluginsList` 的 `empty` 分支在任何发布版本里都走不到（除非资产坏了），空态做不成一扇常驻的门——写在这里，免得以后有人重新发明一次。
- 三个来源汇到同一个函数：文件夹 = 一个目录；.zip = 解到插件目录之外的临时目录；GitHub = 下 codeload zip、解压、剥掉仓库那层根目录。之后都是同一条路：校验 `plugin.json` 与入口文件 → U2 授权卡 → `PluginCatalog.install(Directory)` 暂存换入 → 刷新列表。失败只说一句人话，插件目录一个字节都不动。
- **同名已装按更新处理**（不是朴素覆盖）：替换代码、`data/` 原地保留、用户改过的副本进回收站（一条 `pluginFolder` 条目，`#1167`）；只有新增能力时才再弹一次授权卡（U-Versioning 的「全有或全无」）。
- 「装了但没启用」不新增分组：同一张卡，状态行「已停用」、开关关闭；装完默认启用（授权卡已经点过）。
- GitHub：公开仓库、无 token；地址复用 `GitHubSkillRef` 的解析（仓库链接、tree/blob 子目录、raw）；codeload 下载、main→master 回退、可中断、带进度；**插件上限 64 MB**（技能是 200 MB，不照抄）。下载逻辑抽成公共函数给技能与插件共用——**只抽下载，不抽安装**（再往下两边就分叉：技能强依赖 SKILL.md，插件有自己的清单与上限）。
- 实现拆 E1a（文件夹，source `folder`）/ E1b（.zip，source `zip`）/ E1c（GitHub，source `github`），一次一提交、各跑完整门禁。
- 落地：E1a `ed9bfe1b6`、E1b `1af556f71`、E1c 把下载抽成 `lib/core/services/github/github_source.dart`（`GitHubRef` + `downloadGitHubZip`，带超时与错误分类），技能导入改调它、原有测试全绿；GitHub 表单直接复用 E1b 的 `readPluginImportZipBytes`。
- 稿：`rounds/u-install-entry-a.html`（A）、`-b.html`（B）、`-a2.html`（A2，定稿）。

## A11f — 回传：补写被否，改成阻塞（2026-12-19）

**已定**：**B｜阻塞调用**，并由此删掉 A11c 的整套补写。用户的原话是“写回 tool call 太抽象、不符合上下文进展”——
一手棋不是“往一条已经结束的记录里补一行”，而是“这次调用还没完，用户动一下就完”。

- 为什么 A 不行（不是实现 bug，是形状错）：结果一旦落定就是过去时，模型读到的是一句“某次调用后来被改过”的说明；
  而对话的真实形状是“它还在等”。为了这个形状还专门加了第十八条能力 `chat.submit`，让用户为一条本不该存在的路授权。
- 因此删的是整条路，不是加一层：`PluginSubmitService`、`chat.submit` 网关、能力与文案、`cuplivo.submit`、`pluginTurn`。
- 保留的是 A11c/A11d 里仍然成立的事实：一局一页（实例 = `conv:`）、结果推给已打开的页面。
- 落地：`77d3d99a3`（阻塞调用）、`9d2ac7ecc`（删旧路）。

## A11g — 阻塞调用的形状（2026-12-19）

**已定**：`wait` 由**作者在 manifest 里声明**（`"wait": "user"`，只有这一个合法值，且必须声明 `page`）。模型不能要求暂停：
那等于让模型决定一次生成可以停多久。声明了 `wait` 的工具，宿主先调一次拿**快照**（页面的开场状态），然后登记、打开页面、
等页面回答；页面的 payload 就是工具结果，模型在同一轮里接着走。

- 三个出口，每一个都是答案，没有第四个“永远挂着”：
  - 页面回答 → `{ok:true, …payload}`；
  - 页面消失（关标签、收起侧栏、换会话/换页）→ `{ok:false, error:"cancelled", reason:"the page was closed"}`；
  - 停止生成 → 同样形状，理由写 `the generation was stopped`，走既有的 `ToolCallCancellation.onCancel`，不再造第二个中止机制。
- **没有超时**：离开键盘的人没有撤回他那一手，闹钟不能替他走。
- 取消落到一个收口：`PluginWebClient.cancelWaitForInstance`（三个入口都从这里过），所以“页面没了还留着一个等待”只有一种写法。
- **只有成功载荷才阻塞**（第五次真机测试补的正刀，0.4.3）：`wait` 第一次调用若回答 `{ok:false, error:…}`
  （模型在自己回合就调了 `wait`），那是**这次调用的答案**——原样交回模型，不登记、不开页。之前不看 `ok`，
  于是拿错误对象当页面参数画出一张空棋盘。规则只有一个入口（`runPluginWaitTool`），调用方绕不过去。
  宿主**不**在载荷里找「棋盘」：页面需要什么是一个插件自己的事，把 `cpl-othello` 的字段名写进 `lib/` 是红线；
  页面拿不到棋盘时自己说一句短话（「还没有棋盘，等模型先走一手」）。
- 开页也要能失败：`openPluginToolPage` 返回「页面上屏了没有」，`awaitToolReply` 拿到 false 就取消——
  否则登记还在、页面不在，就是一次没人能答的生成。
- 网关不加新 op：`tool.reply` 本来就是页面回自己那次 `invokeTool` 的通道（runtime 持 token），现在无 token 时落到 gate 的
  `tool.reply`，从 `pageContext` 取 `conversationId`/`callId` 并校验 `pluginId`。**没有能力门**：结束一次用户刚刚亲手回答的调用，
  不是对 App 的新门。
- `context()` 多一个 `waiting`：页面靠它区分“该你落子”和“模型只是在给你看盘”。这一条是 A11g 的副产品，但没有它，
  页面只能靠“回答被拒”来猜。
- shim 升到 4，新增 `cuplivo.reply(payload)`。
- **回答案的契约（第三次真机测试踩到）**：`cuplivo.*` 的每个 host call 都由桥**解包**——resolve 的是宿主返回的
  `result`，拒绝则是**抛** `Error(error)`。页面把 `cuplivo.reply` 当成 `{ok:…}` 信封来读，于是每一手都“失败”：
  宿主其实已经收下（模型接着走了、棋盘等下一次推送才追上），用户却看到「没有交回去：submit was not accepted」。
  修法不是包一层信封，而是页面不再读 `.ok`。契约由 `tool/plugins/othello_page_test.mjs` 用**发布的那段 shim**
  与发布的那份页面直接守（含“答过之后自己的盘面要立刻前进”“终局要当场看得见”“脚注一句话”），并在
  `pr-check.yml` 里单独一步。样例升 0.4.1：修的是随包发布的页面，已装的 0.4.0 要靠版本号才更新得到。
- 落地：`77d3d99a3`；`PluginToolReplies`（单例）+ `test/features/plugins/plugin_wait_call_test.dart` 七个出口各一条。

## A11h — `wait` 与 `play` 拆成两个工具（2026-12-19）

**已定**：**拆**。一个名字背两件事（“看盘”和“落子”）是模型向用户索要坐标的根因：它没有“我现在该停下”这个动作可调。

- 两个工具各一句人话：`wait` 的描述写明“打开棋盘并停在这里，直到用户在页面上落子；返回用户的那一手；不要向用户索要坐标”。
  卡片也给模型和用户各一句（“轮到你落子”/“下一手”）。
- `pendingUser` 删除：轮到谁本来就是 `turn`，`play` 只在模型（黑）的回合可用，`wait` 只在用户（白）的回合可用，
  两次拒绝各自说清“先用 play / 用 wait 让用户落子”。
- 跳过是第三条路：轮到用户而他没有合法点，页面自己说“你无子可落，已跳过”并回一次 `{pass:true, board}`，不重试。
- 落地：`6f4d51df0`；`node tool/plugins/othello_rules_test.mjs` 扩到 271 条（含整局交替与跳过的终局）。

## A11i — 盘面在 wire 上的形状：八行 `.BW`（2026-12-19）

**已定**：**八行、每行八个 `.`/`B`/`W`，a1 在第一行第一列**。内部仍按 64 格算——编码是一层 wire 形状，不是第二块棋盘，
`rowsOf` / `boardFromRows` 是仅有的两个翻译点。

- 为什么改：模型要读盘、页面要画盘，64 项 JSON 数组既长又看不出方向（哪一头是 a1 全靠约定）。
- 入口只收 8×8 的 `.BW`：短一行、多一行、出现别的字符都整份拒收（半读懂的棋盘比拒绝更糟）。
- 比分仍从字符数出来：结果里的 `black`/`white` 与盘面永远一致，页面也边画边数。
- 升级：0.3.x 的 64 格文件（连同 `pendingUser`）读进来，第一次写入就是新形状。
- 落地：`6f4d51df0`。

## A11j — 终局一张结算卡，落子与翻面各一段动画（2026-12-19）

**已定**：**A**。终局时页面顶部换成一张结果卡（谁赢、比分、手数、一句「想再来一局，在对话里说一声就行」），
棋盘留在下面可看；每一手有落下与翻面两段动画，尊重 `prefers-reduced-motion`。

- **动画的前提是按格更新**：原来的 `drawBoard` 每次 `innerHTML` 整块重画，64 个元素全换新，
  动画只能每次都整盘重播。现在是 64 个活到页面结束的 `div`，一次渲染只改字符变过的格子。
- 落子 `drop`：`translateY(-22px) scale(.6)` → 原位，180 ms。翻面 `flip`：绕竖轴 0→180°，
  260 ms，逐子错开 40 ms；**颜色类先换成新色**，转轴到 90° 时棋子正好侧对着，换色由转动本身完成，
  不需要在动画中间跑 JS。
- 动画类只落在「本手改变过的格子」上：结果新增 `flipped: ["d4"]`（本手被翻的坐标），
  `last.flipped` 的计数保留（脚注与测试在用）。`wait` 快照与 `pass` 都不列格子——它们没有落子。
- 结算卡不用按钮：卡上只写「在对话里说一声」，因为叫醒模型是一条新能力，属于下一轮。
- 文案按 a11j 那张表收口：状态行（轮到你 / 轮到模型 / 你无子可落，已跳过 / 终局）、
  本步（`c3 白，翻 1 子`）、等待（`已交回模型，等它接着走`）、失败（`没交回去：…`）各一句。
- 顺带修掉一个开机竞态：新页面被打开与第一次推送几乎同时，赢的若是推送，页面起始时不该再用
  自己加载的参数把它覆盖回去。
- 落地：`3ef840a1a`（按格更新 + 动画 + `flipped`）、本条的第二个提交（结算卡 + 文案 + 0.4.2）。
- 第五次真机测试又补一刀（0.4.3）：模型若在**自己的回合**就调 `wait`，工具回的是失败载荷，而宿主照样阻塞并
  开了一张空棋盘。规则见 A11g 那条「只有成功载荷才阻塞」；`wait` 的描述也改成「先用 play 走自己的一手」。

## A11k — 四个出页面口，一个所有者（2026-12-19）

**已定**：**A2｜一个所有者 + 引用归零才停**。用户指出设置 → 插件那张 panel 也是同一个问题：四个出口各有各的
「关闭」理解，于是看不见的 WebView 一直活着。

- 一个入口：`PluginPages.acquire(key, by)` / `release(key, by)`，`by` 是出口的名字
  （`side-panel` / `route` / `settings-panel` / `workspace` / `wait`）。**同一种出口只算一次**，
  release 幂等——一块表面重建不会把自己的页面 pin 两次，一个 dispose 跑两遍也不会停两遍。
- 归零时按序三件事：取消该页上正在等的调用（`{ok:false,error:"cancelled"}`）→ 卸载宿主里的 view →
  停掉 client 的运行时。「零引用 = 零运行时」是唯一规则，没有「永久不销毁」的例外。
- 一张页可以有两个理由活着：侧栏 + 阻塞调用。离开侧栏只掉一条引用，**正在等的调用自己拿一条 `wait`**，
  所以页面留着；两者都没了才停。反过来也一样：调用结束、侧栏还在，页面继续显示。
- `assertNoOrphans(liveKeys)`：池里活着、却没有任何引用的页就是孤儿。debug 下每次停止后断言一次。
  **默认实例（footer/slot 的引擎）是唯一的例外**：它由一次 `render` 创建，没有任何表面能持有它，寿命是
  运行时池的空闲窗口——把 Othello 的字段名或某个表面写进 `lib/` 才是真的红线。
- 设置里的 panel 改成**自己的 key**（`surface:settings`），工作区同理（`surface:workspace`），不再共享
  footer/slot 的默认实例：这就是「离开即销毁、再进重建」能成立的原因。
- 准备失败（第五次真机测试留下的窄口）走 `stopIfUnpinned`：页面起不来时释放引用，取消等它的调用，
  而不是留到用户关 tab。
- 删会话：`ChatService.onConversationRemoved` → `PluginPages.releaseConversation`，顺带删掉该会话的 tab。
- 代价（写在稿里、这里也记一笔）：设置里来回切会重建页面（200–400 ms 白屏），这是「看不见的 WebView 就是
  没用的进程」的对价。
- 落地：见 `plugin_pages.dart` 与 `plugin_pages_test.dart`（十个用例：四条出口、两向引用、删会话、孤儿断言、
  真实 client 上的进出池）。
- **第六次验收又补一刀（0.4.4）**：页面身份早就是「会话 + 插件」（A11d），可**插件自己的数据**还停在
  「全局一份」——`game.json` 是每插件一个文件，于是上一个对话下到 `turn === ''`，新对话开局就被
  「这一局已经结束了」。修法两层：
  1. 宿主把这次调用知道的事实交给工具：`window.cuplivoTool(name, args, ctx)`，`ctx = {conversationId, callId, locale}`，
     无会话时 `conversationId` 为 `''`；
  2. 样例按会话存：`games/<conversationId>.json`（空 id 用 `games/default.json`），名字只在一个
     `gameKey()` 里生成——页面与工具都调它（入口被内联进文档），所以两边不可能漂成两个文件。

## A11l — 侧栏只在对话里（2026-12-19）

**已定**：**A**｜侧栏只在「正在看某个对话」时存在。第七次验收只剩一个残留：主区域进了设置页，右侧那块
侧栏还挂着棋盘，WebView 继续活着，于是「切设置 / 切对话」都能触发它。

- 判定源是**路由栈**，不是 `ModalRoute.isCurrent`：`DesktopSidePanelRouteScope`（一个 `NavigatorObserver`，
  在 `main.dart` 注册）只数 `PageRoute`——窗口自己的屏是第一条，上面还有 `PageRoute` 就是「没在看对话」。
  **弹窗与菜单不算**：它们是同一屏上的一刻，不是离开（拿 `isCurrent` 判会把打开「+」菜单当成离开，
  侧栏会随之失去焦点与按键）。
- 离开对话：控制器 `setSuspended(true)`——`presentationFor` 返回 hidden，面板内容的 `TickerMode` 关掉，
  A11k 那条「TickerMode 关 = 释放 side-panel 引用」于是照常释放引用（`wait` 还 pin 着时运行时因此不停）；
  **`_open` 与 tab 记录不动**，
  也不写偏好（这是视图状态，不是设置）。
- 回到对话：`setSuspended(false)`，同一个 tab 重建（棋局从 `games/<会话>.json` 恢复）。
- 没有对话打开的首页同样 `conversationId == null` → 悬挂。
- 顺带修一处 A11k 的坑：`SidePanelPluginPage.dispose` 原来自已 `closePanel()`（`setState`），页面在
  整棵树被 finalize 时销毁就会断言；现在用宿主自己的 `dropPanelInstance`（它本来就是为「被拆掉的页面」
  写的：状态当场改，重画排到下一帧）。
- 代价与 A11k 的「切页即销毁」同一个：从设置切回对话会看见侧栏重建（200–400 ms）。
- 落地：`desktop_side_panel_route_scope.dart`、控制器 `isSuspended/setSuspended`、面板 `_syncScope`；
  测试 `desktop_side_panel_test.dart`（进设置 → 不悬挂时有的 pin 归零；弹窗不算离开；回来重建；空首页不挂页面）。

- **第八次验收的修正（A11l 续）**：桌面端根本不走路由——`desktop_home_page.dart` 的主区域是
  `IndexedStack` + `DesktopTab`，「切到设置」是一次 `setState`，`NavigatorObserver` 永远看不到。
  所以「看不看得见」有**两个输入、一个答案**：`DesktopSidePanelScope.onConversation =
  chatTab && !covered`。`covered` 仍是路由那一半（设置二级页、搜索、工作区仍是 `PageRoute`）；
  `chatTab` 由 shell 报进度：`_selectTab`/通知/热键三处都走 `tabShowsConversation(tab)`（公开的
  单一映射，测试按 `DesktopTab.values` 逐个走，新 tab 必须自己回答），面板不读 tab index。
  悬挂仍走同一条路：`setSuspended` → TickerMode 关 → 释放 `side-panel` 引用 **+ 撤回宿主的 panel claim
 （key 与 frame）**。后一步不能省：插件页不是侧栏里的 widget，而是宿主按 rect 画的原生视图，
  「看不见」若只撤引用，棋盘就留在原处（第九次验收的真机缺陷）。有 `wait` pin 时 cancel/unmount/stop
  三件都不发生——那是 A11k 的既定语义——所以屏幕那一半只能由面板自己撤。
  设置里那个 `TickerMode` 注释所说的「插件页挂在设置里」是 `surface:settings` 自己的 key，
  与侧栏的 `conv:<id>` 互不相干：悬挂只释放会话 key，两者不会互相误杀（`plugin_pages_test` 有专门一条）。

## U-WebView-Host A — 插件页回到页面子树（2026-12-20）

**已定：A1。** 两轮 clarity 后的结论；稿与代价表在 `rounds/u-webview-host-a.html`，
备选（保留覆盖层、完全不用 headless）在 `u-webview-host-b.html` / `u-webview-host-a2.html`。

- **根因不是某个 z-index 数字**：插件 WebView 是 App 级覆盖层（`main.dart` 里包住整个 Navigator），
  隐藏时仍是 1×1 的**可见平台视图**，面板在路由转场中量框、直接创建 WKWebView。遮挡、闪烁、
  #1169（首次排版在 1×1 视口里完成，之后只拉伸不重载）、#1170（转场中量框/建视图 + wait 工具的
  `evaluate` 无超时）都是同一结构的结果。
- **抄浏览器的三段式**：从未显示过 = `HeadlessInAppWebView`（真实初始视口，槽位/页脚永不转换）；
  第一次显示 = `headlessWebView` 一次性转换成可见 `InAppWebView`；之后隐藏/显示只切
  `Visibility`/`Offstage`（非 macOS）或压在 opaque backing 下（macOS）；宿主被 pop 时用
  `InAppWebViewKeepAlive` 拆卸，重挂不重载。纹理/hybrid 是 Android 的合成模式，不是可见性开关，
  本版不切。
- **页面自己承载视图**：`PluginPanelPage` / `SidePanelPluginPage` / 设置面板 / 工作区在 body 里挂
  `PluginPageView`；删除 `PluginWebHost` 的 Stack、1×1 `Positioned`、52 pt bar、`panelFrame` 与
  `reportPanelFrameFrom`。抽屉、搜索建议、对话框因此在 WebView 之上，是 Flutter 场景顺序，不是补丁。
- **一次文档的约束不变**：`PluginRuntimeKey` 仍是身份；同一 runtime 只允许一个可见宿主；第二个宿主
  先等，当前宿主不在屏上时让位（keepAlive 重挂，不重载）。`PluginPages` 的 pin 从「按出口名」改为
  **按表面 token 计数**：两条路由/两个 wait 调用是两条引用，弹掉一条不会停掉另一条。
- **顺带修的**：`evaluate` 的 5 s 上限（面板通知/主题/结果推送）、运行时池同一 key 的并发创建合并、
  页面持有者在引擎被正常停掉时的可读恢复（一次重建，第二次显示 broken）。
- **仍需真机验收**：iOS 的 headless→visible 转换、Android 的 1×1 → 真实视口、macOS 的 offstage
  remount、Windows 的 keepAlive 重挂。本机只完成分析器、聚焦测试与 Windows debug 构建；
  iOS/Android 的成功构建不等于运行时正确。

## I-1164/#1166 A — 一页一 key，一 key 一等待（2026-12-21）

**已定：A（rev2）。** 稿与两次修订在 `rounds/i1164-a-one-page-one-wait.md`，被否的排队方案在
`i1164-b-queued-waits.md`。

- **一条路由一个页面 key**：打开同一个插件页不再叠第二份路由，返回用 `popUntil` 回到已有那一条；
  这样「页面在不在」与「谁在等」是同一个 key 上的问题，而不是两套状态。
- **一个 key 一次等待**：同一页面（插件+会话）上的第二次等待被拒绝，返回
  `{"ok":false,"error":"another call is already waiting on this page"}` —— 排队会让两个工具调用
  抢同一份页面状态，且先到的那个永远不知道自己排了多久。
- **reviewer 抓到的第二个缺陷**：等待挂起期间页面上下文还能被更早的那次调用重新绑定。
  `PluginWebClient.prepareInstance` 现在只接受同一页面 key 的上下文，同调用内的空刷新保留原 params。
- 落点：`plugin_pages.dart`、`plugin_wait_call.dart`、`plugin_web_client.dart`；PR #1176。

## I-1165 B2 — 工具卡只在调用进行中内联（2026-12-21）

**已定：B2。** 稿 `rounds/i1165-b2-collapsed-after-settle.md`；被否的 A（真实估高）、B（默认收起）
在 `i1165-a-real-estimate.md` / `i1165-b-collapsed-default.md`。

- 插件工具卡只在 `part.loading` 为真时内联展开；调用结束后卡片收起，内容交给执行详情页。
  理由：一张卡的高度不该由一段流式输出决定，而「结束后还想看」是详情页的问题。
- **估高只留一条规则**：带摘要的工具步骤统一按同一条 extent 规则测量，不再为每种卡各写一份。
  reviewer 发现原稿的估算比实测少 46 px，这一轮由此简化为单条规则（`timeline_visibility.dart`）。
- 落点：`chat_message_widget.dart`、`plugin_tool_result_entry.dart`、`message_list_view.dart`；
  PR #1177。

## I-1167 A — 被覆盖的插件副本并入回收站（2026-12-21）

**已定：A。** 稿 `rounds/i1167-a-unify-into-bin.md`；被否的 B（保留独立 owner 记录）在
`i1167-b-owner-record.md`。

- **两套「保存被替换的东西」的机制合成一套**：插件旧副本进回收站，条目类型
  `RecycleEntryType.pluginFolder`，条目里带 id、名字、版本；`data/`、`.superseded/` 与
  `.install.json` 留在原处。`<plugins>/.trash/` 与「每个插件保留最近五次」整套退役。
- **回收站自己的上限就是唯一上限**：90 天 / 256 MB / 1000 条（`recycle_store.dart`）。
- **fail closed**：回收站拒绝（没空间、被锁、只读根目录）时取消这次更新，而不是就地删除——
  同意卡刚承诺过的代码不能因为回收站不可用就消失。
- **恢复要先问能力卡**：从回收站恢复一个插件目录等于重新装一次，能力清单要再确认。
- 落点：`plugin_catalog.dart` 的 `_preserveCode`、`plugin_folder_policy.dart`、
  `recycle_service.dart`、`recycle_bin_page.dart`、`data_plane` 的 `deleteBusinessRow` 插件分支；
  PR #1179。

## I-1168 B — 让「缺席」可读（2026-12-21）

**已定：B。** 稿 `rounds/i1168-b-absence-readable.md`；被否的 A（把删除当业务事件广播）在
`i1168-a-announce-business-deletes.md`。

- 问题不是「没有删除机制」，而是**两端清单说不清谁删了谁**：一行每轮都被重新盖章（digest 抖动），
  checkpoint 就在「我有了 / 你有了」之间来回推进，缺席于是既可能是删除也可能是没送到。
- **四件事一起做**：停掉 `_publishRow` 每次刷新重写 `installedAt/updatedAt`；插件行与其目录两份清单
  一致时才推进 checkpoint；`deleteBusinessRow` 补上插件分支；blob 落地后让运行中的页面重载
  （`landedPluginIds` 从死代码变成 reloader 的输入）。
- 落点：`plugin_provider.dart`、`sync_engine.dart`、`main.dart` 的 `_wireSyncReloaders`。

## I-1172 A — 从已安装的副本起草（2026-12-21）

**已定：A。** 稿 `rounds/i1172-a-redraft.md`；被否的 B（把改造交给对话里的信任）在
`i1172-b-chat-trust.md`。

- `plugin_new {from: "<id>"}` 从已装副本种子出一份草稿：**代码与清单复制，`data/` 不复制**；
  改草稿不需要审批（它还没生效），`plugin_try` 用来试跑，一次 `plugin_install` 落下并重设
  `.install.json` 基线。
- 一个会话里同一插件只留一份草稿；装完草稿即被消耗。
- 创建器里这一入口叫「编辑插件」，与「新建」并列。
- 落点：`plugin_drafts.dart` 的 `seedFromInstalled`、`plugin_creator_service.dart`、
  `creator-tools.md` §4；PR #1178。

## Device-Name A′ — 配对里的设备名取真名，hello 镜像给对端（2026-12-21）

**已定：A′。** 稿 `design/device-name/a2-derive-local-only.html` 与 `c-refresh-peer-name.md`。

- 身份原来用 `Platform.localHostname` 播种，Android 上它就是 `localhost`，写进 `identity.json` 后再也不变；
  对端的副本又只在配对那一刻取一次，于是存量设备永远显示占位名。
- **取真名**：Android 用系统设备名、取不到退机型；iOS 用 `UIDevice.name`（16+ 无 entitlement 时是通用
  `iPhone`/`iPad`，已在注释里写明）；macOS/Windows 用电脑名；其余主机名；最后落到品牌名。
  占位主机名当作「没有主机名」，所以推导值永远不会是 `localhost`。
- **就地修**：存成 `localhost` 或品牌名的名字视为「没设过」，换成推导值一次，`deviceId` 不动；
  真名字一个字节都不改。
- **对端跟着 hello 走**：名字本来就在 hello 里传（protocol 15），`handleHello` 收到却丢掉。现在两个角色
  都把它镜像进对端记录（`mutatePeer`，空值/同名不写），`customName` 从不被碰——这是存量配对自动变好的那一半。
- 落点：`sync_device_name.dart`、`sync_identity.dart`、`sync_engine.dart`、`sync_panel_body.dart`；PR #1180。

## Sync-Provider — 待定：行被「非用户的写入」盖住（2026-12-21）

**未定。** 四稿在 `design/sync-provider-merge/`：a（只修回执）、b/b2（按字段合并）、
b3（把本机运行状态搬出这一行）、b4（合并方案的对照）。

已查明的事实，留给下一次决策：

- 反馈里说的「回执在判定之前就记了、双方都以为对方是变过的那个人」成立；但 `peerSends` 是**拉**，
  所以结局不是双方干等，而是 PC 的编辑被拉回去（可见、进回收站）或每轮重复拒收（静默）。
- 更深的根因是**一行一个墙上时钟**：provider 行里既有用户改的 `baseUrl`，也有本机运行期写的
  `oauthCredentials`（token 刷新，每次请求都可能触发）、`requiresLogin`、`learnedContextWindows`。
  行 payload 就是 `ProviderConfig.toJson()`，同步时没有剥离——**OAuth 凭证正在被同步给对端**。
- 19 种 business kind 里 8 种有程序写入者（`plugin` 每次启动、`skill` 每次读 SKILL.md、`provider`、
  `mcpServer`、`memoryEntry`、`userProfileField`、`workspace`、`assistant`），但只有 provider 是
  「自动写入的字段」与「对端独立编辑的字段」共处一行。

## Plugin folder sync — 已定并合并（2026-12-27，PR #1182，`a2aae72cf`）

**形状**：插件文件夹改走项目已有的文件平面（第三个 root kind `pluginFolder`），协议 15 → 16；
zip 支线（`PluginDirectorySync`、`plugin-dir` blob、`pluginHashes`、插件摘要的文件夹半边）删除。
删除由**缺席**表达；空根不是删除声明（`PluginFolderRootSource.emptyRootMeansNothing`）。整插件卸载
仍走行级删除。可选设计见 `i1168-c-a-agreed-set.md`（A，未选）、`i1168-c-b-file-plane.md`（B）、
`i1168-c-b2-file-plane.md`（B2，**已选**）。

**合并**（`plugin.json` 的 `sync.merge` union）：两边 stamp 不同的可合并路径双方交换
（`WorkspaceFileAction.mergeBoth`），各自按内容合并。合并产生新文档 → 戳 `max(local, peer) + 1`
（只有真合并过的一方持有），对方已是并集 → 沿用对方戳，字节相同 → 归一到 `max`；不能合并 →
mtime 判定并按「替换」计数。**合并落地不写账本**（直接合并与推送两条路都一样），
下一轮 `mine == peers -> none` 用两边表证明后再写 `(S, S)`。相关 rounds：`i1168-d-*`。

**已知限制**：union 只支持顶层 JSON 数组、删除不传播（无墓碑）、不重算派生字段；mtime 粒度粗于
1 ms 的卷上 `max+1` 会舍回 `max`；`max+1` 不保留（第三台设备可能恰好同戳）。都写在
`_mergeLanding` 的 doc 里。

**真机**（2026-12-27）：卸载不复活、重启不复活、单文件删除消除传播 —— 通过；
`cpl-personal-track` 的并集检查失败 —— 其 0.4.0 `plugin.json` 未声明 `sync.merge`，且数据形状
（嵌套 log、无修改时钟、物理删除）超出 union 能力。另：creator prompt 完全不知道同步存在，
这是它没声明规则的原因。`cpl-token-ratio` 的真机并集未测。

**未定**：creator prompt 补同步契约；personal-track 的 union 路线（宿主嵌套 union vs 插件改形状）；
plugin page 真实来源（F 轮：每插件回环地址 vs 虚拟主机/asset loader；Apple 平台限制），
以及 Windows 插件 WebView profile 隔离是否要做。

## Plugin page origin — 关闭，不合（2026-12-28，PR #1188 closed）

**结论**：G-A（每插件一个回环来源）做完、评审清、真机 gate 过，但**真正的缺陷在插件里**；
修掉插件后旧构建也正常 —— 这个改动没有用户可见收益，PR 关闭、不合。分支 `plugin-page-origin`
留档（8 个提交，6950a074c）。

**误诊经过**。现象是 `cpl-personal-track` 里的原生 date/time 输入在插件页点了没反应。
`picker-probe` 把同一份页面从 `http://127.0.0.1:<port>` 加载后能弹选择器，于是推断
`loadData` + `file://` 的不透明 `data:` 来源是原因（`isSecureContext` false）。按这个推断做了
G-A（`i1168-g-a-loopback-hosts.md`，`i1168-g-b-virtual-host.md` 是被否的备选）。真机 gate 第一次
仍失败：Time 字段还是不弹。查 `ui/index.html` 才看到真凶：

- 弹窗的根是 `<div class="back"><div class="modal" data-act="noop">`（三处：`formHtml` 等）；
- document click delegate 从 target 往上找第一个带 `data-act` 的祖先，找到后先 `ev.preventDefault()`
  再调 `ACT[...]`；`ACT.noop` 是空函数；
- 点击输入框时找到的祖先正是这个 modal —— `preventDefault()` 把原生 picker 的默认动作也取消了。

修在插件数据里（不在 repo）：删掉三处 `data-act="noop"`，并让 click delegate 在事件源是
`INPUT` / `SELECT` / `TEXTAREA` 时提前 `return`。修完后手机与 PC 都能弹选择器，**而且旧构建
（`data:` 不透明来源）也能** —— 来源不是原因。探针那个对比缺对照组：它没有这个 click delegate。

**G-A 留下了什么**（若将来有具体需求可回看）：每插件独立来源 —— Windows/Android 每插件一个
`127.0.0.0/8` 地址（进程内单调、高水位持久化在 `<appData>/plugin-page-origin.json`，host 永不复用）；
macOS/iOS 每插件端口 + `incognito` 的 `WKWebsiteDataStore.nonPersistent()`；Host 头校验 403；
页面 dispose 撤销发布；CSP 放 `'self'` 到 img/font/style、`worker-src 'none'`、`script-src` 仍只有 hash；
页面文档在 `/ui/index.html` 提供；manifest 的路径校验与 origin 用同一个 `isSafePathSegment`。

**为什么不合**：
- 它不再修任何现存症状；修掉插件后旧构建完全正常。
- 收益被抽掉：localStorage 仍按 E-A 用 shim 关着（产品决定），相对资源旧 CSP 本来就挡着，
  安全上下文 API（`crypto.subtle`、clipboard）目前没有插件用。
- 成本大：19 文件 +2554/−154（origin 模块 630 行 + 测试 912 行）；每插件一个常驻回环 listener，
  跨重启的 host 分配标记，Host 校验、dispose 竞态、Apple 的 nonPersistent 差异。
  评审八轮逼出来的全是「换成真实来源之后」才有失败模式（cookie 跨重启复用、地址池、竞态）。
- 旧的不透明来源在隔离上反而更窄：没有 cookie、没有 localStorage、没有同源可共享 —— 浏览器保证的；
  新方案要靠分配逻辑 + Host 校验 + 持久标记去守。

**将来**：真有插件需要安全上下文 API 再重开；首选 G-B（asset loader / `WebViewAssetLoader`，
不开 socket）或更小的方案；Windows 插件 WebView2 profile 隔离也仍是记录在案的后续项。

## #1187｜会话槽位与作者 API（2026-12-31，方案 A）

**结论**：接受方案 A（`chat-slots.md`）。`sidebar.footer` / `composer.header` /
`composer.footer` 三个会话槽位替代只出现在侧栏的 `chat.footer`；11 个槽位名数量不变。
`composer.header` / `composer.footer` 挂在 `inputBarKey` 的测量子树里（输入栏上/下），
多选时随输入栏隐藏；`sidebar.footer` 在 `SideDrawer` 自己的底部列里、不计入
`inputBarHeight`，移动多选时隐藏、桌面多选保持现状。

**契约**：有当前会话时 `render(slot, inputs)` 收到 `{conversationId,
conversationTitle}`，无会话时省略两键；不写进 `cuplivo.context()`，default
runtime 的 context 仍是 `{}`。切会话/标题变化是新 surface（旧树立即隐藏、controller
替换、迟到响应按 epoch 丢弃）；同一会话的 revision/定时/事件刷新保留 controller
与输入状态。runtime key 保持 default，不按会话重建 WebView。贡献这三个槽位要求
`footer`（既有规则同时要求 `storage`）；`chat.read` 不扩，能力仍是 17 个。

**事件时序**：生成事件先写账本，再送进每个 live 页面；该插件所有 live 页面的批次
`evaluate` 真正结束后才 bump 该插件的槽位 revision（`generatedRevision` 仅保留为全局
兼容计数）并通知槽位；没有 live runtime 不
新建页面、不补发、不 bump。**这只保证事件 handler 的同步部分执行**：`emitBatch`
不 await handler 返回的 Promise，async handler 在 `await` 之后更新状态时，必须在完成
后调用 `cuplivo.ui.invalidate(slot)` 请求重画。`cpl-token-ratio` 的 handler 是同步的，
其 summary 在事件送达前已包含本轮，所以 footer 重画后不再重复计数（见
`rounds/i1187-conversation-slots.md`）。
某插件账本 append 失败时该插件不收到这条事件（日志记录），避免事件与账本 summary 分裂。
每个插件的交付独立 bump/通知（不等待其它插件），各插件有独立的 `slotRevision`，
B 的交付不会改变 A 的槽位 revision；render 路径的 ready/evaluate 有界
超时，卡死页面不会冻结其它插件或其它槽位的 revision；首次加载的 `catalog.read` /
`mountView` / `documentFor` / `runtime.load` 也在同一个 `timeout` 内有界失败并清理 view；
`plugin_try` 的 draft 加载同样受 10s 预算约束并释放 view。

**作者 API**：`cuplivo.ui.invalidate(slot)` 走既有 `ui` 通道、`footer` 能力；slot
必须在 `manifest.contributes.slots` 且必须是有宿主重渲染消费者的三个会话槽位，否则
拒绝；同插件同槽位 ≥2 s 节流，窗口内返回
`ok:true,result:false`；只标脏，下一帧只重渲染该插件在该槽位的 surface，不重载文档、
不重建 WebView。已挂载但被遮住的槽位仍会重渲染；未挂载的 revision 保留到下次挂载。
同通道暴露 `cuplivo.ui.open_panel()`：只有当前表面有真实 opener 且插件确有页面
（manifest.ui 非空）才成功，否则返回可读 `ok:false` 错误，不假成功；选中文字动作的
opener 在弹层结束时清除、且只接受该插件 id（同插件其它 surface 在弹层期间的共享是
已知边界）；shim 版本 5。

**作者工具与文档**：`plugin_try` 的 enum/白名单/默认槽位、footer 草稿模板、creator
prompt 同步三个会话槽位、inputs 与 invalidate；新增 `chat-slots.md`，更新
`CONTEXT.md`、`r5`/`r45` 槽位表、`events-and-refresh.md` 与 consent 文案（7 份 ARB）；
`plugin_install` 审批卡与插件详情页也显示 `pluginConsentFooter` 披露。
内置样例 `cpl-hello` 0.1.1、`cpl-token-ratio` 0.2.8 迁到 `sidebar.footer`。

**不在本轮**：`conversation.changed` 事件、向 inputs 加消息条数/用量/正文、按会话建
runtime、数据库 schema 或同步协议改动、右侧话题栏重复挂 footer。

## #1187-A｜槽位作用域（2026-12-31，clarity-myazmt1d-17d97c，方案 A）

**结论**：接受“按插件作用域分流”。`contributes.slots[]` 增加可选
`"scope": "global" | "conversation"`，会话槽位缺省为 `conversation`，其他值在清单
校验时拒绝。

- `conversation`：依赖当前会话，收到 `{conversationId, conversationTitle}`（无会话
  时省略）；切会话/标题变化是新 surface（旧树立即隐藏、controller 替换、迟到响应
  丢弃）。
- `global`：不依赖当前会话，不传 `conversationId/title`；切会话 inputs 不变，
  `PluginSlotView` 不 reload、不 dispose、不显示 loading，controller / JS runtime /
  定时器状态保留；只有定时、`generated` 事件或 `cuplivo.ui.invalidate` 才重画。
- scope 经 `PluginSlotSpec` → `PluginSummary.slotScopes` → `PluginProvider.slotScopeFor`
  到 `PluginFooterSlot` 的 per-plugin inputs（`PluginSlotStrip.inputsByPlugin`）。非会话
  槽位（`selection.actions` 等）不受影响。
- 内置样例 `cpl-hello` 0.1.2、`cpl-token-ratio` 0.2.9 的 `sidebar.footer` 声明
  `"scope": "global"`；creator prompt / `plugin_try` / footer 草稿模板同步说明 scope。
- 授权口径：`conversation` 槽位仍按 `pluginConsentFooter` 披露 id/title；`global`
  不接收这些数据。本轮按用户指示不改 ARB 文案。
