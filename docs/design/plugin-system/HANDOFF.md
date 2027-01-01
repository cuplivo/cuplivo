# 交接：插件系统（2026-12-18）

> **这份文档是过渡件，不是清单。** TODO 的唯一活清单仍是同目录的
> [`todo.md`](todo.md)；决策与理由仍归 [`rounds/decisions.md`](rounds/decisions.md)。
> 本文件只补三件 `todo.md` 里没有的事实：① 重放后的分支/协议状态；② A11 被否之后
> 用户的三条硬要求，以及必须先开的那一轮决策；③ 本周暴露的两个环境陷阱，以及 master
> 上那个待修的 flake。
>
> **读完先做 §4，再做 §5。** §4 是把 `todo.md` 补齐的机械动作（逐条可复制），
> 不做就会漂。

---

## 1. 现在的分支与 PR

| | |
|---|---|
| 分支 | `origin/feat/plugin`，tip `fbb1dfa23` |
| PR | **#1156（draft）** `feat/plugin → master`，358 files，+45768/−325，`MERGEABLE` |
| 本地工作副本 | `D:\Projects\.worktrees\089wkfcf\cuplivo-feat-plugin`，本地分支名 `replay/plugin-6.1.0`（**与远端名不同**，远端就是 `feat/plugin`） |
| 基点 | master `ea0914850`（6.1.0） |
| master 现状 | `38d4e9fea`（6.2.0），比我们的基点新两个提交：`bf135c0ab` 发布正文工具、`38d4e9fea` 版本号 |
| 备份 | `backup/feat-plugin-bc949fee6`（重放前 tip）、`backup/feat-plugin-8bc5c7248`（更早） |

三个提交，顺序不能乱：

```
5a45674d2  replay(plugin): land the plugin feature on 6.1.0
47b52d58f  fix(l10n): re-sync the seven tool-switch keys after the replay
fbb1dfa23  fix(plugin): mount the integration tests through the instance accessor
```

**交接时的 CI 与本地闸口状态**：

- 本地全量 `flutter test`（Windows，`fbb1dfa23` 的树）：**`+16782 ~114`，`All tests passed!`，30:58**。
  Windows 跳过的是 Unix-only 那一批；CI 在 ubuntu 上是 `~28` 跳过，**两边数字不可比**。
- CI：`50290664017`（`fbb1dfa23`）与 `50294294892`（`9a1dfc61b`，纯文档）交接时都还在跑；
  上一次 `50282134308` 在 analyze 步红（§7 第 1 条）。**CI 结论以 `gh pr view 1156` 为准。**
- 已确认绿：`dart analyze --fatal-infos lib test integration_test tool` → 0 issues；
  `flutter test test/features/plugins` → 67 passed；l10n gate 四 locale → 0 pending / 6714 条。
  那三个数字是对 `fbb1dfa23` 这棵树量的，改完要重测。

**合并前要处理的一件事**：PR 的 base 已经前进到 6.2.0。`bf135c0ab` 与 `38d4e9fea`
只碰 `pubspec.yaml`、两份 CHANGELOG 和 `tool/`，预期无冲突，但合并前要么 rebase 到新
master 重跑闸口，要么至少在合并后确认 CI 与 changelog 的落点。别再假设"基点还是 6.1.0"。

## 2. 协议与不变量（重放时定下的，别再动）

- **`kSyncProtocolVersion = 18`**。13 是 master 的 LAN 双栈，14 是 master 的会话输出
  （`sessionFiles`、`/sync/file` 带 `kind` [#1160]），15 在 14 的基础上增加「插件目录 blob +
  `pluginHashes`」，16 把它们移到文件面（`pluginFiles`、`plugin-folder` 根），17 携带
  routed models 与 key groups（provider 行的 `balanceMode`、`keyGroups`，model override 的
  `apiProtocol`、`keyGroupId`，pricing 的 `schedule`），18 把 hello / push / fetch 迁到带序号的
  WebSocket 会话。每件事不同，故不共用一个版本号。
  hello 处理器拒绝其它值，**两端都升，否则不同步**（一个 14 的对端会被拒，而不是半说半不说）。
  断言在 `test/core/services/sync/sync_models_test.dart`、`sync_merge_test.dart`。
- schema 仍是 **9**，没有新表/新列/新索引：插件是 `extension_entity_rows` /
  `tombstone_rows` 里的行，加 `/plugins` 路径区里的文件。
- 备份 archive `current` 4；写 Kelivo 目标的是 **3**；导出时插件 id 去 `plg__` 前缀。
- 用户永远不需要重编译 Dart。`lib/` 里不出现任何 `cpl-*`。

## 3. 重放时做过的适配（改回去会重新炸）

- 侧栏：master 的 sync 常驻条目 **与** 我们的 plugin tab 并存，不是二选一。
- 本地工具：用 master 的新列表承载 `pluginCreator`，不要恢复旧的本地工具面板。
- 审批：不再有 fork 的 `requireOwnApproval` 或三次重试；改用 v1.3.11 的
  `ToolCallPermission.authorize(allowFullAccess: …)`，已安装插件目录写入与 `plugin_install`
  传 `allowFullAccess: false`（full access 会话也必须逐次同意）；旧的同步审批模型没了。
- `conversation_files.dart` 已丢弃（master 删了这条路径）。
- ARB 与指纹按 key 做三向并集；生成文件一律由 `flutter gen-l10n` 产出，原样提交。

## 4. 立刻做：把 `todo.md` 补齐（防漂移的机械动作）

按顺序改，每条都是复制即可：

1. **A11 改写**：状态从「已实现，待 build 验收」改成
   「**功能链已完成，但演示不成立，用户否决（2026-12-18）**」。保留 A11 的发布/执行/入口/
   开关那四段（它们是真的），删掉"同一份 34:30"这句验收——那是假的。
2. **新增 A11a / A11b / A11c**（内容见 §6，直接抄）。
3. **D1 关闭**：六个样例全部交付，各自由 `plugin_builtin_samples_test` 守着。版本清单：
   `cpl-hello 0.1.2`、`cpl-token-ratio 0.2.9`、`cpl-new-words 0.2.5`、`cpl-abyss 0.1.0`、
   `cpl-mini-phone 0.1.1`、`cpl-othello 0.1.1`。
4. **新增 D9**：把 `feat/plugin` 重放到 6.2.0（master 已前进两个提交），验收=全闸口在原范围上绿。
5. **新增 A19**：`docs/flaky-tests.md` §5 那一类里的 `desktop_process_runtime_test` 300 ms 判据，
   单独 PR 修（诊断与修法见 §8）。**不要塞进 #1156。**
6. **D4 补一句**：`dart analyze` 的范围必须是 `lib test integration_test tool`，
   只跑 `lib test` 就是这次 PR 红的直接原因。
7. **新增 D10**：A9 的 `_todo` 处置仍未做；条目数以 `plugin_capability_gate.dart:98` 的
   `operations` 表为准（`_todoOperation(...)` 的那几条就是），不要照抄旧文档里的"13 条"。

## 5. 接下来的顺序

1. **把 #1156 拉绿**：analyze 已修、本地全量已绿（见 §1），只剩 CI 的结论没回来。
2. **A11a/b/c**：先开那一轮决策（§6 的 A 与 B），判完才写码。
3. **A5 `notify`** → **A7 `http` + A6 `secrets`**（单独做 secrets 无用，它存在的意义是给 http 注入密钥）。
4. **A3 `chat.write`**（如果 §6 选了 B，这一步提前）。
5. **A12 / A13 / A14** 三个槽位。
6. **B1 / B2**（面板字号、刷新入口、重复倒计时——用户要一次过目）；**B7**（运行时销毁时机的决策文档）。
7. **发布前 D 组**：D5/D6 真机更新路径 → D2 iOS/macOS → D3 release 性能 → D4 三个集成测试重跑。
8. **F2–F4** 小手机三个界面；**D8** 安装/授权界面重画（单开一轮设计）。
9. **A16 / A17** 技术债与同步接线，按严重度。

## 6. A11 被否之后：三条硬要求 + 必须先定的那一轮

用户原话的意思，按他给的顺序：

**③ 棋盘必须是真起点 + 真规则。** 今天 `assets/plugins/builtin/cpl-othello/main.js:13-18`
直接 `{black:34, white:30, ...}` 种下去，
`ui/index.html:52-63` 的 `board(black, white)` 按这两个数字把前 N 格涂黑、再涂白——
**比分是画出来的，不是下出来的**。要做：4 子开局（d4/e5 白、e4/d5 黑）、合法着法判定、
翻转、双方都无子可下时判终局、一方无着法时跳过，比分**由棋盘数出来**，不存字面量。

**④ `line` 必须是工具入参，不是返回值。** 今天 `main.js:17` 把角色台词塞进工具结果一起回给模型。
要移到 `plugin.json` 的 `tools[0].parameters`（`line`，`type: string`，required，描述写清
「你这步的台词，一句话」），由模型调用时给出，`main.js` 通过 `window.cuplivoTool(name, args)`
收下并随这一步存进 `game.json`。

**⑤ 棋盘要能下，用户落子要回到模型。** 页面点一个合法点 → 这一步要**回到对话**。
两条候选，必须先开 `clarity_round` 定，再写实现：

- **A（窄）**：新增 `cuplivo.submit(result)`，作用域**只有发起这次调用的那一个工具调用**——
  写回那次结果 part 并触发一次后续回复；需要一条新能力（如 `chat.submit`），审批文案只讲
  「把这次工具调用的结果补充回传」，不讲"能发消息"。
- **B（宽）**：实现 `chat.write`，插件能往会话里写消息。能力大，审批要讲清「能替你发消息」。

今天的实现里**两个都没有**：网关 `operations` 表没有 `submit`，`chat.send` 是
`_todoOperation`（`plugin_capability_gate.dart:213`）。被否的 round 是
`clarity-mxpx7bl8-110007`——它否的是 ③④⑤ 的整体方案，不是 A/B 这两条候选本身。

把下面三条抄进 `todo.md`（§4 第 2 条）：

```markdown
### A11a. 棋盘：真起点、真规则、真比分

| | |
|---|---|
| 状态 | 未开始；A11 被否后重开 |
| 下一步 | `main.js` 建 8×8 初始盘面（4 子开局），实现合法着法与翻转；比分由棋盘统计，删掉 `black:34/white:30` 字面量；`ui/index.html` 按盘面渲染，不再按数字涂格 |
| 验收 | 首帧是 4 子开局，比分 2:2；下一步合法着法改变盘面与比分；双方无着法时终局；任何时刻比分都等于盘面统计 |
| 出处 | `assets/plugins/builtin/cpl-othello/main.js:13-21`；`ui/index.html:52-63`；round `clarity-mxpx7bl8-110007` 的 ③ |

### A11b. 台词改成工具入参

| | |
|---|---|
| 状态 | 未开始；A11 被否后重开 |
| 下一步 | `plugin.json` 的 `tools[0].parameters` 加 `line`（string，required）；`main.js` 从 `cuplivoTool(name, args)` 收下并存进这一步；工具结果里不再返回 `line` |
| 验收 | 模型请求里的工具 schema 含 `line`；不给 `line` 调用失败且理由可读；页面显示的台词来自这次调用参数（改台词重跑，页面跟着变） |
| 出处 | `main.js:17,23`；`plugin.json:23-38`；round `clarity-mxpx7bl8-110007` 的 ④ |

### A11c. 页面落子回传对话（先开 round 定 A/B）

| | |
|---|---|
| 状态 | 未开始；**阻塞在一轮决策**：A=`cuplivo.submit(result)`（窄，只作用于这次工具调用）vs B=`chat.write`（宽，能发消息） |
| 下一步 | 开 `clarity_round` 定 A/B（审批文案、能力名、失败回显一起定），再实现；页面加可点棋盘与「该你了」提示 |
| 验收 | 用户点一个合法点 → 会话里出现一条由这次落子驱动的回复；拒绝/超时给出可读结果且盘面不脏；插件没有超出所选能力 |
```

> 2026-12-19 追记：⑤ 最后选的既不是 A 也不是 B——`chat.submit` 加了又被删，真正的形状是**阻塞调用**，见下一节。

## 6b. A11c 之后：回传从「补写」改成「阻塞」（2026-12-19）

A11c 按 **A（`cuplivo.submit` + `chat.submit` 能力）** 落地了，也能跑通，但用户看了不满意，原话是：
**“写回 tool call 太抽象、不符合上下文进展。”** 这句话不是嫌实现糙，是说形状错了：一手棋被塞进一条已经结束的记录里，
模型读到的是“某次调用的结果后来被改过”，而对话的真实形状是“它还在等”。

所以整条路被删掉，换成：**工具调用自己不结束，用户在页面上的动作就是它的结果。**

- `chat.submit` 与它的文案、`cuplivo.submit`、`invitation`（`callId#turn`）、`pluginTurn` 全部删除；能力回到 17 条。
  留给下一位的判断是：**一条只服务于“补写已结束结果”的能力，本来就是不该存在的门**——用户还得为它授权。
- 工具侧声明 `"wait": "user"`（作者写，模型不能要求暂停），宿主先取一份**快照**当页面开场，再登记、开页面、等回答；
  页面的 `cuplivo.reply(payload)` 就是工具结果，模型在同一轮里接着说。样例因此拆成 `wait` 与 `play` 两个工具（0.4.0）。
- 三个出口都是答案：回答、页面消失（关标签/收侧栏/换页）、停止生成（`ToolCallCancellation.onCancel`）。**没有超时**。
- 盘面在 wire 上改成八行 `.BW`（a1 左上），分量仍由字符数出来。
- 细化在 `rounds/decisions.md` 的 A11f/A11g/A11h/A11i；验收在 `todo.md` 的 A11c/A11d。
  代码入口：`plugin_tool_replies.dart`、`features/plugins/services/plugin_wait_call.dart`、`plugin_capability_gate.dart` 的 `tool.reply`。

## 7. 环境与命令（每条都踩过）

1. **analyze 的范围必须与 CI 一致**：`dart analyze --fatal-infos lib test integration_test tool`。
   只跑 `lib test` 会漏 `integration_test/`——**这就是 #1156 这次红的直接原因**
   （三个文件还在调已改签名的 `viewFor(String)`）。修法见 `fbb1dfa23`。
2. **format 用 CI 的 Dart**：`pr-check.yml` 钉 Flutter 3.47.6 / Dart 3.13.0；
   提交前 `dart format --output=none --set-exit-if-changed <changed files>`。
3. **l10n gate**（改过 `lib/l10n/` 才需要）：
   `$env:APPDATA` / `$env:LOCALAPPDATA` 指到 `$PWD\.tmp\dart*`，然后
   `python tool/l10n/translate.py check`；新键先
   `python tool/l10n/translate.py sync --locales ko,ru,tr,zh_Hant --no-generate`
   再 `flutter gen-l10n`，生成文件**原样提交**。偶发需要重跑一次。
4. **测试范围**：普通改动只跑相关目录；跨特性/大合并跑全量 `flutter test`，外加
   `dependencies/markstream` 的 `dart analyze` 与 `flutter test`。
5. **push 走 bridge**：`git push origin HEAD:refs/heads/feat/plugin`。`--force-with-lease`
   只能提权单跑一次，之前先推 `backup/*`。
6. **本会话的坑（不是仓库的坑）**：这个 worktree 是旧插件建的，共享 git 目录在
   `D:\Projects\cuplivo\.git`（工作区之外）。沙箱下任何**新 ref / worktree** 都写不进去
   （`cannot lock ref` / `Permission denied`），`enter_worktree` 也死在同一处。所以切回
   `D:\Projects\cuplivo` 用正常终端做分支操作：
   `git fetch origin && git switch --track origin/feat/plugin`（主目录现在是 master 的
   checkout `38d4e9fea`，插件代码不在上面）。
   残留物：`D:\Projects\.worktrees\089wkfcf\cuplivo-feat-plugin\.agents\worktrees\workspace-process-flake`
   ——空目录，已被 `.gitignore` 第 70 行 `/.agents/` 忽略，**没有**产生分支，可直接删。

## 8. master 的红：`desktop_process_runtime_test`（未修，单开 PR）

**现象**：`38d4e9fea`（6.2.0）push 检查 `16568 passed, 1 failed, 28 skipped`。失败用例
`DesktopProcessRuntime background children stop after the shell exits (cancel=false)`，
`TimeoutException after 0:00:05`。

**判据**：`test/core/services/workspace/desktop_process_runtime_test.dart:400-426`。那次 run 的
timeout 是 `cancel ? 10s : 300ms`；`ready` 由第一个 `CommandOutput` 完成，外层等 5 s。
runner 一忙，`/bin/sh` 还没 `printf` 出子进程 pid，300 ms 先到 → **一个 CommandOutput 都没有**
→ `ready` 5 s 超时。同一用例 `cancel=true`（10 s）通过，这就是证据。

**为什么本地测不到**：用例 `skip: !isUnix`，Windows 永远跳过。

**修法（最小）**：两档都用 10 s 的 run timeout，把判据交给
`await done.timeout(const Duration(seconds: 2))` 与 `expect(exit.timedOut, isFalse)`——
"shell 退出即结束、不等被继承的管道"这个真主张由 2 s 的 `done` 承载，300 ms 不再决定结论。
顺带把 `:443` 的 `Future.delayed(1100ms)`（对 `sleep 1` 只有 100 ms 余量）放宽到 2 s。

**验证**：只能靠 PR 自己的 ubuntu CI（本地没有 POSIX 路径）；它改的是测试时序，不动产品。
出处：`docs/flaky-tests.md` §5 把 `.timeout(` 当判据列为一类结构隐患。

## 9. 架构地图（找代码从这里进）

| 想知道 | 打开 |
|---|---|
| 渲染客户端、per-instance 调用 | `lib/core/services/plugins/plugin_web_client.dart` |
| `PluginRuntimeKey`（pluginId + instanceId）、池上限 3/6、淘汰 | `lib/core/services/plugins/plugin_runtime_pool.dart` |
| 真页面挂在哪、`viewForInstance` | `lib/features/plugins/widgets/plugin_web_host.dart` |
| 页面侧 `window.cuplivoTool`、事件队列 | `lib/core/services/plugins/plugin_web_runtime.dart` |
| CSP、`connectSource`、九个 `--cpl-*` 主题变量 | `lib/core/services/plugins/plugin_web_sandbox.dart` |
| **能力表的唯一权威**（`_todoOperation` 即未实现） | `lib/core/services/plugins/plugin_capability_gate.dart:98` |
| 清单解析、目录、安装记录与来源 | `plugin_manifest.dart` / `plugin_catalog.dart` / `plugin_install_record.dart` |
| 工具发布过滤、重载、`modified` 标记 | `lib/features/plugins/providers/plugin_provider.dart` |
| A11 的侧栏页与结果入口卡 | `lib/features/side_panel/widgets/side_panel_plugin_page.dart`、`plugin_tool_result_entry.dart` |
| 内置样例清单（装盘只认这里列的文件） | `assets/plugins/builtin/index.json` |

## 10. 硬经验（这几类坑会重复）

- **平台视图身份**：wrapper 形状变化、keyless 列表的外层控件，都会让平台视图重建，
  症状是 `Future already completed`、`MissingPluginException`、别的插件一起坏。
  改 widget 树必须保住稳定的 wrapper 链，最外层带 `ValueKey`。
- **新样例过两道资产清单**：`pubspec.yaml` 只列目录不递归，`ui/` 要单独一行；
  `assets/plugins/builtin/index.json` 的 `files` 漏一个就装不到盘。
  `plugin_builtin_samples_test` 守着两道，别绕过它。
- **不要用短墙钟当判据**：300 ms / 1.1 s 这种余量在负载下就是随机红（§8 就是这么来的）。
  轮询条件，超时时报出"什么没出现"。
- **一个数字只对它量的那棵树成立**：改完重跑再说绿；历史数字要标明是历史的。

## 11. 红线（出现下面任何一条，就是漂移了）

- 加 DB schema、加表/列/索引、加迁移 —— **禁止**。
- 破坏 Kelivo 兼容导出（archive 3、`plg__` 前缀剥离）。
- 让用户重编译 Dart 才能用插件。
- `lib/` 里出现 `cpl-*`；样例不随包发布；为了省事砍功能。
- 跳过 `clarity_round` 直接做可见 UI 改动。
- 用户偏好：**先看设计再写码**；界面紧凑、不说 SI 话；**不接受假演示**（摆出来的东西必须是算出来的）；
  每个单元做完开一次 `clarity_test` 让他自己验；他自己测，不代他下结论。

## 12. 文档与轮次索引

- 决策汇总：`rounds/decisions.md`；槽位现状：`rounds/slot-readiness.md`；
  面板审计：`rounds/audit-token-ratio-panel.md`；历史欠账：`follow-ups.md`；
  活清单：`todo.md`。`rounds/` 下现有 140 个文件，命名规则是 `u-<主题>-<变体>`。
- A11 相关三轮：`clarity-mxpnm4af-14190f`（实现轮，已完成）、
  `clarity-mxoydf2y-4a7341`（D8 的出处）、**`clarity-mxpx7bl8-110007`（被否，见 §6）**。
- 起止状态若与本文不符，以 `git log origin/feat/plugin` 与 `gh pr view 1156` 为准；
  本文的时间点是 2026-12-18 20:20（UTC+8）。
