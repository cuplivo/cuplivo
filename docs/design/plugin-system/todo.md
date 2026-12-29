# 插件系统：待办

> **唯一的活清单。** 决策与理由在 [`rounds/decisions.md`](rounds/decisions.md)，槽位现状在
> [`rounds/slot-readiness.md`](rounds/slot-readiness.md)，面板审计在
> [`rounds/audit-token-ratio-panel.md`](rounds/audit-token-ratio-panel.md)，
> 历史欠账在 [`follow-ups.md`](follow-ups.md)——**那些是出处，这里只排期**，状态只在本文件改。
>
> 交接状态见 [`HANDOFF.md`](HANDOFF.md)：分支与协议、A11 被否后的三条要求、
> 待修的 master flake，以及本文件哪几条已经过期。
>
> 每条四样：**状态**（未开始 / 进行中 / 被谁阻塞）、**下一步**（一句可执行的）、
> **验收**（怎么知道做完了）、**出处**（`file:line` 或设计稿）。
> 组内按建议顺序。修改本文件时只改状态列与新增条目，不改别人的结论。
>
> **改内置样例必须抬版本号；指纹只是兜底，不是替代。** 样例随包发布，安装是"拷一份到用户
> 目录"：包里的 `main.js` 变了而 `plugin.json` 的 `version` 没变，App 就认定"已是最新"，用户
> 机器永远停在旧副本上——A11d 给 `cpl-othello` 加 `pendingUser` 时正是这样漏了抬版本，真机上
> 于是"AI 既下黑又下白"，排查时还以为是规则错了。兜底是 `.install.json` 里的
> `bundledCodeHash`：`refresh` 把包内文件的指纹与磁盘上的比一遍，不一致就列成"有更新"（走同
> 一条更新入口，用户改过的副本照样先进 `.trash`）。它能救"忘了抬版本"，但抬版本才说明改了什么。

## A. 已决策但未实现

### A1. 用量面板的峰谷比例

| | |
|---|---|
| 状态 | 未开始 |
| 下一步 | 面板按每条记录的 `at` 自己算峰/谷（`PEAK_WINDOWS` 已在 `main.js:8`），在卡片底部渲染「峰 61 : 谷 39」，替换现在每张卡重复的倒计时 |
| 验收 | 造两条一峰一谷的记录，面板显示两组数字且加起来 100；`U-Usage-1` 的「峰谷用比例」在界面可见 |
| 出处 | `rounds/decisions.md` U-Usage-1；`ui/index.html` 的 `render()`；账本无 peak 字段但 `at` 足够 |

### A2. U-Panel 的「管理页 + 面板页」——已核对，关闭

| | |
|---|---|
| 状态 | 已完成（无需动作） |
| 下一步 | 无。两页都在：行 → 面板（`plugin_list_view.dart:152`），齿轮 → 管理页（`:162`） |
| 验收 | — |
| 出处 | `rounds/decisions.md` U-Panel；`plugin_detail_page.dart` |

### A3. 能力 `chat.write`（`cpl-qqbot`）

| | |
|---|---|
| 状态 | 未开始；被 A4/A5 挡（要先有事件与审批） |
| 下一步 | 在发送前加一个可拒绝/可改写的钩子（`home_page_controller.dart:1852`），追加回复走 `chat_service.dart:3951` |
| 验收 | 一个插件能改写一条将发的消息并给出理由；拒绝时像内建工具一样有理由；不改 DB schema |
| 出处 | `plugin_capability_gate.dart`（`chat.send`/`chat.rewrite` 是 `_todo`）；`follow-ups.md` §14 |

### A4. 能力 `events`（订阅推送）

| | |
|---|---|
| 状态 | A4.1 代码完成（2026-12-13），待 build 验收；A4.2 推后（判据见下）。设计见 [`rounds/u-events-a4.md`](rounds/u-events-a4.md) |
| 下一步 | A4.1：验收 `cpl-token-ratio` 发一条消息后页脚下一帧更新、插件不落盘；A4.2 等「没有运行时也不丢」的 append-only 收件箱方案，暂不动 `plugin_usage_ledger` |
| 验收 | 见设计 §7：基础档无正文且字段完整；缺 `usage`/`events` 不投；`chat.read` 才有 `content`；render 在飞时 FIFO；插件卡死 2 s 不拖慢生成；token-ratio 发一条消息后页脚下一帧更新，且插件不落盘 |
| 出处 | [`rounds/u-events-a4.md`](rounds/u-events-a4.md)；[`rounds/u-usage-events-spec.md`](rounds/u-usage-events-spec.md)；`plugin_web_bridge.dart`；`plugin_events.dart`；`plugin_capability_gate.dart:202` |

### A5. 能力 `notify`（`cpl-personal-track`）

| | |
|---|---|
| 状态 | 未开始 |
| 下一步 | 通用 `show(pluginId, title, body)` + 独立渠道，复刻 `notification_service.dart:171` 的路径 |
| 验收 | 插件发一条通知，点开回到对应会话；桌面按现有能力降级为无操作 |
| 出处 | `plugin_capability_gate.dart` `notify.show` |

### A6. 能力 `secrets`（密钥，设备本地）

| | |
|---|---|
| 状态 | 未开始；但**单独做完不可用**——插件拿密钥是为了发请求，而 `http` 也是 `_todo` |
| 下一步 | 先做 A7，再用 `FlutterSecureStorage` 按 pluginId 命名空间存 `secret.*` |
| 验收 | 密钥不出现在 UI、日志、导出与同步包；卸载即删 |
| 出处 | `plugin_capability_gate.dart` `secret.has/set`；`backup_secure_password_store.dart:24` 可复用 |

### A7. 能力 `http`（宿主代发，含密钥注入）

| | |
|---|---|
| 状态 | 未开始 |
| 下一步 | 在网关里实现 `http`：URL 过 `PluginSandbox.connectSource` 的白名单，密钥由宿主注入而不进沙箱 |
| 验收 | 白名单外的主机被拒且可读；密钥从不出现在页面里 |
| 出处 | `plugin_capability_gate.dart:85`；`plugin_web_sandbox.dart` 的 `connect-src` |

### A8. 能力 `theme.tokens`（`cpl-abyss`）

| | |
|---|---|
| 状态 | 已完成（2026-12-12）：`35ba3912b` 收侧 + `5155c14eb` 气泡渲染与 `cpl-abyss`；整份样式、按三个角色分别设、4.5 对比度闸、禁用即回默认 |
| 下一步 | 无。全局主题仍未拆进插件，另开一轮 |
| 验收 | 装 `cpl-abyss` 后气泡按角色变色，浅深各一套；一个低对比度提交被拒且插件读到原因；禁用插件气泡立刻回默认；未授权的插件无法改 |
| 出处 | `rounds/decisions.md` U-Bubble；`chat_bubble_style.dart:11-43`；`settings_provider.dart:3490-3492`；`plugin_capability_gate.dart:202` |

### A9. 其余 `_todo` 存根的处置

| | |
|---|---|
| 状态 | 未开始；**先决定实现还是删除**（`ui.footer`、`providers.list`、`providers.balance`、`usage.summary`、`chat.count`） |
| 下一步 | 逐条判断：`ui.footer` 已被 GenUI 槽取代（删）；`usage.summary` 已被账本取代（删）；`providers.*` 与 `chat.count` 保留并实现 |
| 验收 | 网关的 `_todo` 从 11 条降到 0 或每条的保留理由写在注释里（条目清单与 D10 同一份） |
| 出处 | `plugin_capability_gate.dart:85-193`；`_todo` 工厂 `:252` |

### A10. 槽位 `workspace`（`cpl-mini-phone` / `cpl-pyrun` / `cpl-personal-track`）

| | |
|---|---|
| 状态 | 已完成（2026-12-12）：`9b4221d34` 行就是门、panel/workspace 恰有其一；`275a4499f` `cpl-mini-phone` |
| 下一步 | 无 |
| 验收 | 点「小手机」整窗打开、标题栏正确、返回后文档不重载；点「深渊」行不进任何页面；桌面与移动各一次 |
| 出处 | `rounds/decisions.md` U-Workspace-Entry；`rounds/u-workspace-entry-a2.html`；`plugin_web_host.dart:203`；`plugin_summary.dart:107`（`hasPanel`） |

### A11. 槽位 `chat.webview`（`cpl-othello`）

**状态：功能链已完成，但演示不成立，用户否决（2026-12-18）。** 发布 → 执行 → 入口 → 侧栏/全屏 → 开关连成一条：

- **发布**：助手 `localToolIds` 里有该插件的 `plg__<id>__<tool>`，且插件仍启用、仍有 `tools` 授权时，schema 才进模型请求；缺一个就不发。
- **执行**：`plg__` 调用落到插件默认实例，页面 `window.cuplivoTool(name,args)` 返回 JSON；超时/缺处理器/非对象都是可读 `tool_error`，不假装成功。
- **入口**：结果写进工具调用 part；结果下方出现入口卡，卡片标题取自插件 `card`。
- **侧栏/全屏**：入口用 `instanceId = callId` 打开独立实例，桌面侧栏、手机全屏；页面用 `cuplivo.context()` 拿 `params`、`conversationTitle`、`messageIndex`，只读、不提供落子。
- **开关**：助手设置 → 本地工具，每个“已装 + 已授权 tools + 声明工具”的插件一行；总开关一次写入/移除全部当前工具 id，齿轮逐项勾选，默认关闭，新装工具保持关。

验收：只在助手 A 打开 `cpl-othello`，助手 A 的请求里有 `plg__cpl_othello__wait`/`plg__cpl_othello__play`，助手 B 没有；在 A 里让模型调用后入口出现，点开侧栏/全屏看到的是这次调用的页面；关掉总开关后下一次请求立刻不含该工具。

出处：`plugin_provider.dart`（发布过滤）、`tool_handler_service.dart`（执行/审批）、`plugin_web_runtime.dart`（页面 JSON）、`plugin_tool_result_entry.dart`（入口）、`side_panel_plugin_page.dart`（侧栏/全屏）、`assistant_settings_edit_local_tools_tab.dart`（开关）；round `clarity-mxpnm4af-14190f`。

### A11a. 棋盘：真起点、真规则、真比分

| | |
|---|---|
| 状态 | 已完成（2026-12-18）：`ef14359ca` 建了初始盘面与整套规则；`c24941f95` 把台词按步落盘（A11b 的那一半） |
| 下一步 | 无。页面自 A11g 起可落子，但那一手不是“回传”，而是它正在等的那次调用（见 A11c） |
| 验收 | 首帧是 4 子开局，比分 2:2；下一步合法着法改变盘面与比分；双方无着法时终局；任何时刻比分都等于盘面统计——四条现在由 `tool/plugins/othello_rules_test.mjs` 在 CI 上守（`Othello sample rules` 一步） |
| 出处 | `main.js` 的 `opening`/`flipsFor`/`legalMoves`/`viewOf`；`ui/index.html` 的 `drawBoard`；round `clarity-mxpx7bl8-110007` 的 ③ |

### A11b. 台词改成工具入参

| | |
|---|---|
| 状态 | 已完成（2026-12-18）：`93ef53ba5` 把 `line` 变成 required 入参并从结果里拿掉；`c24941f95` 改成每次调用各留一句（`steps` 日志 + 结果里的 `step`） |
| 下一步 | 无。结果仍不带 `line`；页面按 `step` 取自己那一句，读不到就不显示，不退回“最新那句” |
| 验收 | 模型请求里的工具 schema 含 `line`；不给 `line` 调用失败且理由可读；页面显示的台词来自这次调用参数（改台词重跑，页面跟着变）——schema、失败路径与按步取台词都由 `othello_rules_test.mjs` 守着 |
| 出处 | `plugin.json` 的 `tools[0].parameters`；`main.js` 的 `withStep`/`viewOf`（`step`）；`ui/index.html` 读取 `steps[step].line`；round `clarity-mxpx7bl8-110007` 的 ④ |

### A11c. 页面落子回传对话

| | |
|---|---|
| 状态 | 已按**阻塞口径重做**（2026-12-19）：A11c 的补写被 A11f 否决，整条路（`chat.submit`）已删；现在是「调用不结束，用户落子即结果」——`77d3d99a3`、`9d2ac7ecc` |
| 下一步 | 无。`cpl-othello` 0.4.4：`wait` 阻塞到用户落子，`play` 立即返回；只有成功载荷才阻塞（失败原样交回模型，不开页）；页面只在一份正在等它的调用上可点，其余情况写明只读；终局在落子那一页换成结算卡（比分、胜方、手数），棋盘留在下面；**棋局按会话存**（`games/<conversationId>.json`，`ctx.conversationId` 来自宿主） |
| 验收 | 模型调 `wait` → 侧栏出现棋盘且调用**没有结束**（工具卡仍在进行中）；用户点一个合法点 → 那一手成为工具结果，模型在同一轮里接着说；关掉页面 / 收起侧栏 / 停止生成 → 结果是 `{ok:false,error:"cancelled",reason:…}`，不挂起、盘面不脏；同一调用第二次回答被拒（`already answered`）。（**真机尚未验证**，host 侧由 `plugin_wait_call_test.dart` 七个出口与网关 `tool.reply` 用例覆盖） |
| 已知限制 | 没有超时是**有意的**：离开键盘的人没有撤回他那一手。页面关闭也算取消，所以“关掉再看一眼”会结束这一次等待，模型需要重新 `wait`。`wait` 的审批发生在打开页面之前（A11e 的开着才算），阻塞期间不再问第二次。**回答案的契约是“解包 + 抛错”**：`cuplivo.reply` resolve 的就是宿主的 `result`，拒绝才抛 `Error`；页面读 `.ok` 会把每一手都判成失败（0.4.1 修的就是这个，`tool/plugins/othello_page_test.mjs` 守着） |
| 出处 | 登记表：`plugin_tool_replies.dart`；等待与出口：`features/plugins/services/plugin_wait_call.dart`；网关 `tool.reply` 与 `context().waiting`：`plugin_capability_gate.dart`；页面通道 `cuplivo.reply`：`plugin_web_bridge.dart`（shim 4）；页面 `cpl-othello/ui/index.html`；rounds `rounds/a11g-blocking-a.html`、`rounds/a11f-single-source-a.html` |

### A11d. 一局一页、一手一回合

| | |
|---|---|
| 状态 | 已完成（2026-12-18）：round `clarity-mxt5m87r-dc1773` 选了 **A（一局一页）**；`d125322c5` |
| 下一步 | 无。实例身份是 `conv:<conversationId>`；结果落定后宿主推给已打开的页面（`window.cuplivoResult`），页面就地重画，不重载文档 |
| 验收 | 同会话两次调用只产生一个实例；推送到达后页面收到一次并就地重画；轮到用户时（`turn` 为白）带 `move` 的 `play` 被拒并提示用 `wait`，轮到模型时 `wait` 被拒并提示先 `play`。（**真机尚未验证**） |
| 出处 | `plugin_runtime_pool.dart` 的 `PluginRuntimeKey.conversation`；`plugin_web_client.dart` 的 `pushResult`；`tool_handler_service.dart` 的插件分支；`main.js` 的 `MODEL`/`USER` 回合判定（`pendingUser` 已由 A11h 删除）；`cpl-othello/ui/index.html` 的 `cuplivoResult`；round `clarity-mxt5m87r-dc1773`（[`rounds/a11d-one-page-per-game.html`](rounds/a11d-one-page-per-game.html)） |

**移动端的欠账（2026-12-19 记录，本轮不做）**：同一会话的第二次 `wait` 会再 push 一层路由，同一个 instance 于是有两层页面叠着；应当是复用已有路由，或先弹回再压入。桌面侧栏不受影响（聚焦同一个 tab）。

### A11e. 插件工具的审批照 MCP

| | |
|---|---|
| 状态 | 已完成（2026-12-18）：round `clarity-mxt5m87r-dc1773` 收敛成「照 MCP」——每工具一个「需要审批」、默认关；助手级免审清单与子页两稿作废。`4fae85455` |
| 下一步 | 无。开关在「助手 → 本地工具」的齿轮里；判定只有一份（`PluginToolApproval.authorizeOnce`），执行处不再写第二份 |
| 验收 | 开关默认关时不弹卡；打开后弹卡；全权限时仍只问一次；偏好键有 registry 行；工具卡标题不再是 `plg__…`，参数标签优先用 schema 的 `title`。阻塞工具（`wait`）也照此：问了才打开页面，阻塞期间不再问第二次；`wait` 与 `play` 是两个各自可勾的工具。（**真机尚未验证**） |
| 出处 | `plugin_tool_approval.dart`；`business_settings_router.dart` 的 `plugin_tool_approval_v1` 行；`assistant_settings_edit_local_tools_tab.dart` 的 `_PluginToolsDialog`；`tool_handler_service.dart`；`plugin_tool_context.dart` 的 `pluginToolTitle`/`pluginParameterLabel`；round `rounds/a11e-approval-a5.html` |

### A11k. 四个出页面口收到一个所有者

| | |
|---|---|
| 状态 | 已完成（2026-12-19）：round `clarity-mxtwvut0-bcbfd4` 选了 **A2（含设置 panel）**；`PluginPages` 一个入口、引用归零才停 |
| 下一步 | 无。`by` 只有五个名字（`side-panel` / `route` / `settings-panel` / `workspace` / `wait`）；新表面一律 `acquire/release`，不要自己 `stopInstance` |
| 验收 | 四个出口各自释放后池里没有该 key；**切页即销毁**（侧栏从插件页切到别的 tab、设置里离开 panel、手机返回、工作区退出，都不再留着 WebView）；**主区域离开对话即释放**（进设置、进搜索、进任一全屏页、回到空首页——侧栏不显示、该会话的插件运行时不在池里，A11l）；设置里再进一次是**重建**（新 runtime），不是复用；显示与 `wait` 两条引用：留一条页面就活着，两条都没了才停；删会话 → 该会话所有 key 停掉、别的不受影响；`assertNoOrphans` 在故意漏 release 的用例里会红（证明它不是空转）。（**真机尚未验证**） |
| 出处 | `lib/features/plugins/services/plugin_pages.dart`；四条出口 `desktop_side_panel_controller.dart` / `side_panel_plugin_page.dart` / `plugin_panel_page.dart` / `plugins_settings_pane.dart`；`plugin_wait_call.dart` 的 `wait` 引用；`chat_service.dart` 的 `onConversationRemoved`；`test/features/plugins/plugin_pages_test.dart`；round `rounds/a11k-page-owner-a2.html` |

### A12. 槽位 `chat.message.actions`

| | |
|---|---|
| 状态 | 未开始；风险高（同一文件桌面/移动两份字面量 + 右键菜单第三份） |
| 下一步 | 把 `showMessageMoreSheet` 的返回值从闭枚举 `MessageMoreAction` 换成「闭枚举 + 动作回调」，三份字面量一起改 |
| 验收 | 插件动作出现在「更多」里并回插件；桌面与移动各验一次 |
| 出处 | `message_more_sheet.dart:31,106,146,477`；`chat_message_widget.dart:2399` |

### A13. 槽位 `composer.actions`（为 `cpl-qqbot` 铺路）

| | |
|---|---|
| 状态 | 未开始；最小 |
| 下一步 | 在 `chat_input_bar.dart:3389` 的 `_OverflowAction` 列表末尾加一条，宽度交给 `LayoutBuilder` |
| 验收 | 插件动作出现在输入框左侧或溢出菜单里；不破坏既有 16 个动作的溢出顺序 |
| 出处 | `chat_input_bar.dart:3375,3389,5514,5220` |

### A14. 槽位 `settings.section`

| | |
|---|---|
| 状态 | 未开始；中 |
| 下一步 | 在设置页加一个「插件区」锚点，按 `contributes.slots` 渲染，一个设置页只登记一次 |
| 验收 | 两个插件各放一段设置，互不影响；搜索仍能找到 |
| 出处 | `rounds/slot-readiness.md` 一 |

### A15. `selection.actions` 的覆盖面与动作粒度

| | |
|---|---|
| 状态 | 已完成（2026-12-13/14）：`PluginSummary.actions` 带 id/title/icon；`inputs.action` 把动作 id 送进页面；选择工具栏主位 ≤2、其余进「更多」；挂 8 个读面：聊天消息、`workspace_tool_detail`、`markdown_file_preview`、`skill_detail`、`genui_source_selection`、`translation_output`、`markdown_export_preview`、`markdown_playground_page` |
| 下一步 | 无。**产品决定**：读面接，复制/导出动作面不接——`select_copy_dialog`、`select_copy_page`、`select_copy_sheet`、`message_export_sheet` 的目标是选定范围然后复制，插件动作会跟它抢位置；`focusedSelection` 与 7 处原生 `SelectionArea` 不管 |
| 验收 | 同一个插件的两个动作能分别显示并收到不同 `inputs.action`；清单顺序即按钮顺序；360px 下第 3 项起进「更多」 |
| 出处 | `rounds/a15-selection-actions.html`；`plugin_selection_action.dart`；`selection_quick_toolbar.dart`；`plugin_summary.dart` |

### A16. `follow-ups.md` §14 的七条技术债

| | |
|---|---|
| 状态 | 未开始（按严重度 7→2） |
| 下一步 | 见 §14 的表，逐条；前两条是「guest 内存无上限」与「账本 60 KiB 静默停记」 |
| 验收 | 每条的复现步骤在 `follow-ups.md` 里，修完在那边勾掉并在本表删除 |
| 出处 | `follow-ups.md` §14（7 条：内存、60 KiB、append 竞态、焦点、Material 控件、recordKey、`.tmp/.bak`） |

### A17. 同步接线余项（`follow-ups.md` §15）

| | |
|---|---|
| 状态 | 未开始；4 条 |
| 下一步 | ① 两引擎端到端同步测试；② 删除是否传播（墓碑）；③ 行里的 `dirHash` 会腐坏；④ `stop()` 与 `_starting` 竞争 |
| 验收 | 两台设备各跑一个 `SyncEngine` 互传一个插件；卸载后对端不再推回 |
| 出处 | `follow-ups.md` §15 的 1–4 |

### A18. `plugins` 路径区与创作上下文

| | |
|---|---|
| 状态 | 已完成（2026-12-12）：`ecf06731b` 把 `/plugins` 作为独立路径区（草稿在 `<plugins>/.drafts/`）；`7368a088c` 给 creator 一个只含 `/plugins` 的 pluginsOnly 文件工具上下文（读已装代码免卡、写已装代码要审批）；`7223add78` 全权限下已装插件写仍单独审批，读写统一走 `read_file`/`write_file`/`edit_file` |
| 下一步 | 无。后续 A4 从 `/plugins/<id>` 取可预览文件；创作上下文保持三个工具（`plugin_new`/`plugin_try`/`plugin_install`） |
| 验收 | `/plugins/<id>` 的 `read_file` 卡片可预览；草稿写免卡、已装写要审批（含全权限）；`/chat` 与 `.trash` 被拒 |
| 出处 | [`rounds/creator-arch-facts.md`](rounds/creator-arch-facts.md)；[`rounds/creator-arch-plan.md`](rounds/creator-arch-plan.md)；`workspace_runtime.dart`、`workspace_file_access.dart` |

### A19. master 的红：`desktop_process_runtime_test` 的 300 ms 判据

| | |
|---|---|
| 状态 | 未开始；**单独 PR 修，不要塞进 #1156** |
| 下一步 | 两档都用 10 s 的 run timeout，把结论交给 `await done.timeout(const Duration(seconds: 2))` 与 `expect(exit.timedOut, isFalse)`；顺带把 `:443` 的 `Future.delayed(1100 ms)`（对 `sleep 1` 只有 100 ms 余量）放宽到 2 s |
| 验收 | `38d4e9fea` 上 `DesktopProcessRuntime background children stop after the shell exits (cancel=false)` 在 ubuntu CI 稳定绿；本地 Windows 永远跳过（`skip: !isUnix`），只能靠 PR 的 CI |
| 出处 | `test/core/services/workspace/desktop_process_runtime_test.dart:400-426`；`HANDOFF.md` §8；`docs/flaky-tests.md` §5 |

### A20. 本地 l10n gate 在 Windows 上挂住

| | |
|---|---|
| 状态 | 未开始；`tool/l10n/translate.py:157` 用 `flutter/bin/dart.bat` 包装器，它会无限重试 `bin/cache/flutter.bat.lock`，所以 `python tool/l10n/translate.py check` 在本机会挂住；`AGENTS.md` 写的是「invokes the SDK's own `bin/cache/dart-sdk/bin/dart`」，与代码不符 |
| 下一步 | 二选一，选定后写在这行：①改代码——`validate()` 用 `bin/cache/dart-sdk/bin/dart(.exe)`，与文档一致；②改文档——`AGENTS.md` 与 `tool/l10n/README.md` 写明包装器的锁行为与绕法 |
| 验收 | `python tool/l10n/translate.py check` 在本机能跑完并给出四个 locale 的结论；若选②，文档描述与代码行为一致 |
| 出处 | `tool/l10n/translate.py:157`；`AGENTS.md` 的「Localization gate」；`tool/l10n/README.md` |

## B. 审计与调研的结论（我提的）

### B1. 面板字号与刷新控件（颜色已由 B9 解决）

| | |
|---|---|
| 状态 | 未开始；只剩两件，都需要一次 UI 过目 |
| 下一步 | ① 系统字号：宿主把 `MediaQuery.textScaler` 交给页面（`--cpl-scale` 或 `clock().textScale`），页面用它乘字号；② 标题栏要不要 ⟳ / ⋯（今天没有刷新入口，靠 5 分钟定时） |
| 验收 | 系统字号放大后面板文字跟着变大；刷新入口有明确位置且不重载文档 |
| 出处 | `rounds/audit-token-ratio-panel.md` 第 12、8 条；页面尺寸全是 px |

### B2. 面板信息取舍：重复倒计时、空态、点卡片

| | |
|---|---|
| 状态 | 未开始；同 B1 一次过目 |
| 下一步 | 每张卡重复的倒计时收进顶部；首日空态收起切换按钮；按供应商时点卡片改成展开/收起或去掉手势 |
| 验收 | 三张卡只有一个倒计时；没有记录时只有一个引导句；点卡片有可见反馈 |
| 出处 | `rounds/audit-token-ratio-panel.md` 第 5、17、18 条 |

### B3. 面板历史（90 天账本只看得到今天）

| | |
|---|---|
| 状态 | 已完成（2026-12-12）：`e231bfbd4` 今天/7 天/30 天、缓存、限流、不闪 |
| 下一步 | 无 |
| 验收 | 能看昨天的数字，且与账本文件一致 |
| 出处 | `rounds/audit-token-ratio-panel.md` 第 11 条 |

### B4. `workspace` 入口 —— 见 A10（此处不重复）

### B5. 动作元数据 + 选择区补全 —— 见 A15（此处不重复）

### B6. 样例能跑起来的总序

| | |
|---|---|
| 状态 | 未开始；依赖 A8/A10/A11/A13 |
| 下一步 | 按 `slot-readiness.md` 三的顺序：workspace → 动作元数据 → theme 气泡 → composer → events/notify → chat.write → chat.webview |
| 验收 | 每个样例装得上、点得开、界面有东西 |
| 出处 | `rounds/slot-readiness.md` 三 |

### B7. 缺失的文档：运行时的销毁时机

| | |
|---|---|
| 状态 | 未开始；**决策缺口**（U-Panel-Surface 只定了「不重载」，没定「什么时候必须销毁」） |
| 下一步 | 写 `rounds/u-runtime-disposal.md`：面板关闭、切 Tab、插件禁用、池淘汰、进后台、崩溃，各自是「保留 / 丢弃 / 重建」 |
| 验收 | 六种事件各有明确动作，且每条都能在代码里指到一行 |
| 出处 | `rounds/u-panel-surface.md`；`plugin_runtime_pool.dart` 的淘汰与空闲 |

### B8. `theme.tokens` 气泡形态 —— 见 A8（此处不重复）

### B9. 网页面板的语义色与深浅色 —— 已定 A，已落地

| | |
|---|---|
| 状态 | 已完成（2026-12-10）：round `clarity-mxgdbrqu-ec671f` 定 **A｜宿主注入 CSS 变量**，落地在 `c1b5f3770`（九个 `--cpl-*`，切主题用一次 `evaluate` 重写，文档不重载）。用户真机验过浅色与深色 |
| 下一步 | 无。要加第十个值只能改 `PluginSandbox.themeVariables` 那张表（测试钉住键集合） |
| 验收 | — |
| 出处 | `rounds/u-theme-bridge-a.html`；`plugin_web_sandbox.dart` 的表；`plugin_web_host.dart` 的 `pluginThemeTokens` |

## C. 生词本 `cpl-new-words`

### C1. 词源解析：结论是**样例侧**，不是宿主缺能力

| | |
|---|---|
| 状态 | 已完成（2026-12-10，`fcc59aa33`）：提示词改成 JSON、解析容错、失败时把宿主原话显示一行；版本 0.2.0 → 0.2.1 |
| 下一步 | 无。验收下一条留着记录它当初坏在哪 |
| 验收 | 未绑定模型时卡片显示"没有为「释义与词源」绑定模型"，而不是什么都不显示；绑定后释义与词源两行都在；模型多回一行、少回一行都不会整段丢失 |
| 出处 | `assets/plugins/builtin/cpl-new-words/main.js:121-144`；`plugin_capability_gate.dart:122-158`（`llm.generate` 是真实现） |

### C2. 复习面板：形态已定为**乙**（插件自带网页）

| | |
|---|---|
| 状态 | 已完成（2026-12-10，`76ce80f20`）：`ui/index.html` 已交付，**乙**形态（插件自带网页）；`panelSurface()` 与只服务它的 `dueList`/`daysBetween` 已删除，`main.js` 只回答 `selection.actions`。清单补了 `ui` 与 `workspace` 能力，版本 0.2.2 |
| 下一步 | 无。用户真机验过（卸载重装路径） |
| 验收 | 列表行的面板可点开；打开看到「今天要复习 · N」；点「复习」不重复计次；深浅色走 `--cpl-*`（B9） |
| 出处 | `assets/plugins/builtin/cpl-new-words/ui/index.html`；round `u-c2-review-panel-b.html`；`76ce80f20` |

### C3. C2 是否依赖 `selection.actions` 的动作粒度：**不依赖**

| | |
|---|---|
| 状态 | 已判定（2026-12-10）：**不依赖 A15**。复习面板的入口是面板内的列表（`panelSurface` 已按到期时间排好），保存入口是 `selection.actions` 的单个动作，今天就能用；**只有**将来要做「选中一句 → 挑其中某个词单独复习 / 朗读 / 收藏」这类一选多项的入口，才需要动作粒度 |
| 下一步 | 无（C2 若按甲/乙落地，入口仍是面板内列表）；把这条结论写进 C2 的设计里 |
| 验收 | C2 的设计文档里写明「入口 = 面板内列表，不依赖动作粒度」 |
| 出处 | `main.js:214-221`（保存入口）、`:171-207`（复习列表）；A15 |

## D. 发布前

### D1. 六个 `cpl-` 样例——已交付，关闭

| | |
|---|---|
| 状态 | 已完成（2026-12-18）：六个样例全部交付，各自由 `test/core/services/plugins/plugin_builtin_samples_test.dart` 守着 |
| 下一步 | 无。版本清单：`cpl-hello 0.1.0`、`cpl-token-ratio 0.2.7`、`cpl-new-words 0.2.5`、`cpl-abyss 0.1.0`、`cpl-mini-phone 0.1.1`、`cpl-othello 0.3.0` |
| 验收 | 六个都随包发布，装得上、打得开；`plugin_builtin_samples_test` 对每个样例的清单、入口、页面与两道资产清单都有断言 |
| 出处 | `rounds/decisions.md` 轮 6b；`test/core/services/plugins/plugin_builtin_samples_test.dart` |

### D2. iOS / macOS 各跑一次

| | |
|---|---|
| 状态 | 未开始；只在 Windows 与 Android 上验过 |
| 下一步 | 两个平台各跑 `integration_test/plugin_web_render_test.dart` 与一次手工打开面板 |
| 验收 | 渲染、沙箱、面板三项在两平台绿；WKWebView 的 CSP 行为与 Windows 一致 |
| 出处 | `rounds/decisions.md` U-Merge-Ready「仍开着的都不是阻塞」 |

### D3. release 性能数字

| | |
|---|---|
| 状态 | 未开始；现有数字是 debug 构建 |
| 下一步 | `flutter build --release` 后跑 `integration_test/plugin_web_render_test.dart`，记首次与稳态两行 |
| 验收 | 首次 < 1 s、稳态 < 10 ms（现有的 debug 基线是 592–742 ms / 2–5 ms） |
| 出处 | `rounds/perf-webview-2026-12-01.md` |

### D4. 集成测试在新基线上重跑

| | |
|---|---|
| 状态 | 未开始；重放到 v1.3.8 之后没重跑过（`TODO.md` 标「重放后未重跑」） |
| 下一步 | 跑 `integration_test/plugin_web_render_test.dart`、`plugin_web_sandbox_test.dart`、`plugin_web_panel_test.dart` |
| 验收 | 三个文件全绿，且 `loads=1`（面板不重载）仍成立；`dart analyze --fatal-infos` 的范围必须是 `lib test integration_test tool`——只跑 `lib test` 就是这次 PR 红的直接原因 |
| 出处 | `TODO.md` 的闸门表 |

### D5. 真机验证：更新时新增能力会重新询问

| | |
|---|---|
| 状态 | **未经真机验证**（2026-12-10）。`6fac27c20` 之后用户是**卸载重装**走的，绕过了更新路径；目前只有 widget 测试覆盖（`plugin_consent_card_test` 的 "an update asks again only when it adds a capability"） |
| 下一步 | 装 `cpl-new-words` **0.2.1**（没有 `workspace` 能力的版本）→ 点「更新」到 0.2.2 → 应弹同意卡并列出新增能力 |
| 验收 | 点更新弹卡且列出新能力；取消后版本停在 0.2.1；同意后才变 0.2.2。不弹卡就是回归，按 `confirmPluginUpdate` 查 |
| 出处 | `6fac27c20`；`rounds/decisions.md` 验收矩阵「升级插件」那行 |

### D6. 更新对话框真机验证（`f97e19c64`）

| | |
|---|---|
| 状态 | **验不了 / 未验证**（2026-12-13）：样例已更新到 0.2.6 且是最新版，没有「更新」可点，更新路径触发不了。widget 测试已覆盖嵌套 Navigator 的 pop |
| 下一步 | 下次任意样例版本号 +1 后：① 让插件处于**停用**状态点「更新」，应**不**弹「你改过这个插件」；② 先改已装 `main.js` 再点更新，应弹窗、正常关闭，背后的插件面板不消失 |
| 验收 | 停用不算改过；改过才弹；确认/取消都只关对话框，设置面板仍在 |
| 出处 | `f97e19c64`；`plugin_consent_card.dart` 的 `confirmPluginOverwrite`；`plugin_catalog.dart` 的 `.disabled` 标记 |

### D7. 插件目录的回收站没有入口

| | |
|---|---|
| 状态 | 已完成（2026-12-21，`#1167`）：`.trash` 并进全局回收站。更新/卸载/对端删行都落成一条 `pluginFolder` 条目（id、名称、版本在条目里，`data/` 原地保留），回收站页面就是入口，可分辨、可还原（还原先过插件授权卡）；旧设备上的 `.trash` 由首次 `scan()` 收编 |
| 下一步 | 无 |
| 验收 | 回收站里能按版本看到并还原插件代码条目；还原要过授权卡；`<plugins>/.trash` 不再产生 |
| 出处 | `#1167`；`recycle_store.dart` 的 `pluginFolder`；`recycle_actions.dart` 的同意卡 |

### D8. 安装/授权界面需要重画

| | |
|---|---|
| 状态 | 未开始（2026-12-16）：现有安装同意卡是旧的信息密度，A11 的侧栏页面、工具注入和只读上下文需要一版专门的安装/授权设计 |
| 下一步 | 单开一轮设计：插件名、能读什么、能写什么、工具调用会显示什么卡片、拒绝后的后果；不要把这版塞进 A11 的实现稿 |
| 验收 | 用户安装前能看懂“它能看见这条消息的定位，看不到聊天正文”；新增写权限必须重新弹 |
| 出处 | A11 round `clarity-mxoydf2y-4a7341` 的第 4 条 comment |

### D9. 把 `feat/plugin` 重放到 6.2.0

| | |
|---|---|
| 状态 | 未开始；PR #1156 的 base 已前进到 6.2.0（`38d4e9fea`），比我们的基点 `ea0914850` 新两个提交 |
| 下一步 | 重放到 6.2.0（`bf135c0ab` 发布正文工具、`38d4e9fea` 版本号）；两个提交只碰 `pubspec.yaml`、两份 `CHANGELOG` 和 `tool/`，预期无冲突 |
| 验收 | 全闸口在原范围上绿：`dart analyze --fatal-infos lib test integration_test tool`、相关 `flutter test`、l10n gate；changelog 的落点正确 |
| 出处 | `HANDOFF.md` §1；`git log origin/master` |

### D10. A9 的 `_todo` 处置仍未做

| | |
|---|---|
| 状态 | 未开始（2026-12-18 核对）：A9 列的处置一条都没落地 |
| 下一步 | 按 A9 的判断逐条处置：`ui.footer` 与 `usage.summary` 删；`providers.list`/`providers.balance`/`chat.count` 保留并实现；`http`、`chat.send`、`chat.rewrite`、`notify.show`、`secret.has`、`secret.set` 各归已有条目 |
| 验收 | `operations` 表里的 `_todoOperation(...)` 从 **11 条**降到 0，或每条的保留理由写在注释里；这 11 条是 `ui.footer`、`providers.list`、`providers.balance`、`usage.summary`、`chat.count`、`chat.send`、`chat.rewrite`、`notify.show`、`secret.has`、`secret.set`、`http` |
| 出处 | `lib/core/services/plugins/plugin_capability_gate.dart` 的 `operations` 表（2026-12-18 逐条数过；旧文档写的“13 条”不作数） |

### D11. 合并 #1156 前补 changelog 与版本号

| | |
|---|---|
| 状态 | 未开始；#1156 现在只有代码：两份 changelog 没有插件系统条目，`pubspec.yaml` 还是 6.2.0 |
| 下一步 | `CHANGELOG.md` 与 `CHANGELOG_CN.md` 各加一条 keep-a-changelog 的 `Added`（插件系统：运行时、能力表、六个样例、A11 系列），顺序与措辞两边一致；`pubspec.yaml` 的 `version: X.Y.Z+N` 抬一位；release 正文中文段在前、英文段在后，两段都从 changelog 取 |
| 验收 | 两份 changelog 同条目同顺序；版本号只在 `pubspec.yaml` 改、tag 为 `vX.Y.Z`；release 正文两段与 changelog 对得上 |
| 出处 | `AGENTS.md`「Releases」：版本号只在 `pubspec.yaml`、两份 changelog 同步、release 正文两段 |

### D12. 指纹命中但版本相同：「更新」要说清它更新的是什么

| | | |
|---|---|
| 状态 | 未开始（2026-12-19）：内置样例的更新判定先看 `bundledCodeHash` 指纹、再看版本号（`8db638e07`），所以「代码变了但作者忘了抬版本」也能更新。可这时对话框仍按版本号说“0.4.0 → 0.4.0”，读起来像什么都不会发生 |
| 下一步 | 用现有更新入口，只改文案：指纹不同而版本相同那一支说“这次更新改的是代码（版本没变）”，并照旧列出新增能力（若有）；不新增更新机制、不加第二个按钮 |
| 验收 | 造一个“同版本、改一行 `main.js`”的内置样例：点「更新」→ 文案说的是代码变了，不是版本升级；取消后什么都不变；同意后才替换。已有两条 D6 的检查（停用不算改过、改过才弹窗）仍然成立 |
| 出处 | `plugin_catalog.dart` 的 `bundledCodeHash` 判定与 `pluginUpdate*` 文案；`8db638e07` |

## 经验：加样例要过两道资产清单

新样例的 `ui/`（或任何新文件）漏一道就是"页面一片空白"，而两道都不会报错：

1. **`pubspec.yaml`** —— Flutter 只列**目录**、不递归，所以 `assets/plugins/builtin/<id>/ui/` 要单独一行，否则文件**不进包**；
2. **`assets/plugins/builtin/index.json`** —— `installBuiltin` 只复制这里 `files` 列出的文件，否则**装不到磁盘**。

两道都有守卫：`plugin_builtin_samples_test` 的 "every sample file ships and every sample folder is declared"
遍历每个样例的每个子目录与每个文件，漏一处就红。`2c19d53ce` 就是两道都漏了（清单里还有它的失败输出）。

## E. 插件创作工具链

顺序是「先能装，再能写，最后能验」：没有安装入口，AI 写出来的插件没地方去。

### E1. 安装入口：从文件夹 / .zip / GitHub 导入

| | |
|---|---|
| 状态 | **已完成**（2026-12-11）：E1a 从文件夹 `ed9bfe1b6`、E1b .zip `1af556f71`、E1c GitHub；三种来源共用 `install(Directory, source:)`，草稿与已装代码走 `/plugins` 路径区。GitHub 的下载抽成 `GitHubRef` + `downloadGitHubZip`（解析 / codeload / main→master / 可中断 / 超时 / 进度），技能导入改调它并保持原有测试全绿 |
| 下一步 | 无。剩余想法：私有仓库 / token 认证未做（只支持公开仓库）；下载器目前把整包读进内存（插件上限 64 MB，技能 200 MB） |
| 验收 | 选一个含 `plugin.json` + `main.js` 的目录 → 列表出现、可启用、能用；清单不合法时给出可读原因且不落盘；zip 解包不越出安装目录；缺 `plugin.json` 与多层目录两种坏包各有原话；同名导入后旧文件不残留、`data/` 保留、改过的副本在 `.trash`；`.install.json` 的 source 按入口写 `folder`/`zip`/`github`；GitHub 导入能分出仓库不存在/私有、没有插件、网络失败、超时四种错 |
| 出处 | `plugin_catalog.dart`（`install(Directory)`）；`rounds/decisions.md` U-Install-Entry；`rounds/u-install-entry-a2.html`；`plugin_install_record.dart:28` |

### E2. 内置安装的来源写成 `builtin`

| | |
|---|---|
| 状态 | 已完成（2026-12-11，`006c0b484`） |
| 下一步 | 无 |
| 验收 | 装一个内置样例后，安装记录里写的是 `builtin`；`creator` 与 `folder` 在 E1/E3 里出现 |
| 出处 | `plugin_catalog.dart:238`；`plugin_install_record.dart:28` |

### E3. creator mode：让 AI 写插件

| | |
|---|---|
| 状态 | **已完成**（2026-12-11）。三个工具＝`plugin_new`（新建）/ `plugin_try`（试跑）/ `plugin_install`（安装）；`plugin_write` 已删除，读写复用工作区文件工具（`/plugins` 路径区）。草稿在 `<plugins>/.drafts/`（`ecf06731b`），绝不进列表；提示词约 770 tokens，写明 `/plugins` 路径、读已装代码免卡、写已装代码要审批。设计见 [`creator-tools.md`](creator-tools.md) 与 [`rounds/creator-arch-plan.md`](rounds/creator-arch-plan.md)；提交：草稿与服务层、试跑与拍平、安装与卡、开关与提示 |
| 下一步 | 无（等用户 build 后的验收；开关行由既有的 `_LocalToolRow` 决定） |
| 验收 | 关着时上下文里没有任何 creator 提示；打开后 AI 能 `plugin_new` 建一个只含 `plugin.json` + `main.js` 的插件，写 `/plugins/.drafts/<id>`、`plugin_try` 试跑、`plugin_install` 装上 |
| 出处 | `rounds/decisions.md` U-Creator；[`creator-tools.md`](creator-tools.md)；[`rounds/creator-arch-plan.md`](rounds/creator-arch-plan.md) |

### E4. 验：改完能刷新

| | |
|---|---|
| 状态 | 已完成（2026-12-13）：`_afterInstall` 停运行时 + 清主题；`onPluginCodeChanged` 在文件工具写成功后标 `modified`；`reloadCode(id)` = stop + 清主题 + refresh；列表状态行加「已改过」，行上出现「重新加载」。待 build 真机验收 |
| 下一步 | 无。验收：改已装 `main.js` 后行显示「已改过」和「重新加载」；点它再打开面板是新行为；install 后旧页面已停 |
| 验收 | 改 `main.js` → 行出现「已改过」；点「重新加载」→ 面板读到新内容；install 后运行时已停；新增一个文件 → 列表里出现 |
| 出处 | `plugin_provider.dart` 的 `_afterInstall`/`markCodeChanged`/`reloadCode`；`workspace_tools_service.dart` 的 `onPluginCodeChanged`；`plugin_list.dart` 的 `pluginStateModified`/`pluginReloadAction` |

## F. 样例：小手机

### F1. 窗口与状态栏布局

| | |
|---|---|
| 状态 | **已完成**（2026-12-13）：状态栏独占顶部 40px；三个页面从 `top:40px` 开始；`.phone` 固定 390×844，由 `fit()` + `ResizeObserver` 等比缩放；主屏只留日期，时间只在状态栏；右侧信号格/电池改为 CSS 绘制；版本 0.1.1 |
| 下一步 | 无。真机装 0.1.1 看窗口偏矮时是否整体缩小、状态栏是否不再被页面压住 |
| 验收 | 390×844 及更矮窗口下无文字重叠；锁屏/主屏/便签的顶部都不盖住状态栏；主屏无第二个时间；颜色仍走 `var(--cpl-*)` |
| 出处 | `assets/plugins/builtin/cpl-mini-phone/ui/index.html`；用户 2026-12-13 真机诊断与模型对已装副本的修复 |

### F2. 主屏另外三个图标

| | |
|---|---|
| 状态 | 未开始；F2–F4 都是新界面，做之前各自开一轮 round |
| 下一步 | 先定每个图标做什么：时钟＝世界时间还是秒表；相册读什么图、存在哪（当前 `storage` 只存 JSON，不是文件系统）；设置能改什么（时间格式/主题/通知？） |
| 验收 | 三个入口各自有明确的一句话目的、数据来源与不做列表；round 判完才写实现 |
| 出处 | 用户 2026-12-13；当前样例 `cpl-mini-phone` 的 `notYet` toast |

### F3. 锁屏交互

| | |
|---|---|
| 状态 | 未开始；现在点一下直接进主屏，没有解锁动作 |
| 下一步 | round 定：上滑/点击解锁，还是锁屏只作展示、直接进主屏；若做上滑，失败/取消怎么表现 |
| 验收 | 真机上从锁屏到主屏的路径唯一且可取消；不出现“点了没反应”或误触直接进入 |
| 出处 | 用户 2026-12-13；`ui/index.html` 的 `#lock` click 监听 |

### F4. 便签的编辑体验

| | |
|---|---|
| 状态 | 未开始；现在能写、能存、能列，不能改一条或删一条 |
| 下一步 | round 定编辑/删除入口（点一条进入编辑？长按菜单？滑动删除？）及撤销/确认；仍存 `notes.json` |
| 验收 | 改一条后列表与 `notes.json` 同步；删一条有确认或可撤销；空列表文案仍正常 |
| 出处 | 用户 2026-12-13；`ui/index.html` 的 `renderNotes`/`saveNote` |

## 下一步做哪一件

**E1（安装入口）。** 理由：A10 已经把"打开"这条路打通，但今天能被打开的插件只有内置样例——`install(Directory)`
写好了却没人调用。没有这一步，E3 让 AI 写出来的插件无处安放；有了它，E3 才有意义，E4 才有东西可验。

## 流程约定

**每做完一件，开一次 `clarity_test` 给用户验**（构建命令、三到七步场景、失败特征、回滚），
不再让用户临时构建、也不再靠口头描述判断做完没有。
