# v1 内置插件清单（修订版）

> 修订自 `r6-scope-samples.md`。两处变化：
> 1. **阅读模式按 A 处理——留在宿主**，移植 v3 那个全屏页（`origin/archive/v3.2.1`），
>    它不再占插件示例的名额；
> 2. 你的另一条要求：**插件要用的接口尽早放开**。所以这份清单把"接口"和"示例"分开排：
>    接口在 P1 一次开到位，示例分批跟上。

## 1. 接口先开：P1 一次开完 16 个能力

不等示例。宿主侧的实现、Lua 侧的名字、每条的拒绝路径，在 P1 全部落地，每条带一个最小用例：

| 能力 | Lua 侧长什么样 | 最小用例 |
| --- | --- | --- |
| `storage` | `cuplivo.store(op, key, value)` | 写读一个键 |
| `chat.read` | `cuplivo.usage.summary{...}`、`cuplivo.chat.count{}` | 页脚读用量（已跑通） |
| `chat.write` | `cuplivo.chat.send{...}`、`cuplivo.chat.rewrite{...}` | 往会话发一条（需审批卡） |
| `events` | `cuplivo.on('message.new', fn)` | 收到事件后 invalidate |
| `notify` | `cuplivo.notify(title, body)` | 弹一条通知 |
| `secrets` | `cuplivo.secret.has(name)` / `cuplivo.secret.set(name, v)` | 存一个 key，读回 `has=true` |
| `http` | `cuplivo.http{...}` | 代理一次 GET |
| `tools` | `cuplivo.tool{...}` → 工具声明 | 插件工具出现在模型工具表 |
| `prompt` | `cuplivo.prompt.inject{...}` | 一段提示词被注入（Creator Mode 用） |
| `workspace` | `cuplivo.workspace.*` + `workspace` 槽位 | 开一个隔离 WebView |
| `theme` | `cuplivo.theme.tokens{...}` | 改一个 token |
| `ui` | `cuplivo.genui{...}` + 11 个槽位 | 页脚画一行（已跑通） |

**顺序**：`ui` / `storage` / `chat.read` / `events`（P1 第一批，页脚与面板要它们）→
`tools` / `prompt` / `selection` / `theme`（P1 第二批）→ `chat.write` / `notify` / `workspace` /
`secrets`（P1 第三批，危险面最大的放最后，每条都要有拒绝路径的测试）。

## 2. v1 发哪几个示例

| # | 插件 | 用到的接口 | 工作量 | 为什么在 v1 |
| --- | --- | --- | --- | --- |
| 1 | `cpl-hello` | 无 | 极小 | 证明"能装、能渲染、能卸载" |
| 2 | `cpl-token-ratio` | `ui`(footer) `chat.read` `storage` | 小 | **已端到端跑通**（真解析器零诊断） |
| 3 | `cpl-new-words` | `ui`(panel) `chat.read` `selection` `http` `storage` | 中 | **面板+表格已跑通**；划词动作是 `selection.actions` 的第一个真实用户 |
| 4 | `cpl-abyss` | `theme` `ui`(settings.section) | 中 | `theme.tokens` 的唯一用户；设置区槽位的第一个真实用户 |
| 5 | `cpl-chinese-checkers` | `ui`(chat.webview) `tools` `events` | 高 | 三方回调（WebView ↔ Lua ↔ 工具）只有它能压出来；观感最强 |
| 6 | `cpl-mini-phone` | `workspace` `tools` `storage`（+ `notify` `events` 可选） | 中 | 唯一把 `workspace` 槽当"整页 App"压的样例；不需要宿主新增能力 |

覆盖：11 个槽位里的 **9 个**（差 `sidebar.header` / `sidebar.footer`，它们没有天然的真实用户，
等有插件需要再开）；16 个能力里的 **12 个**（差 `chat.write` / `prompt` / `secrets` / `http` 之外的
边角——`chat.write` 与 `prompt` 由 Creator Mode 的 P2 验证）。

## 3. 押后到 v1.1 的三个

| 插件 | 为什么押后 |
| --- | --- |
| `cpl-personal-track` | 试验分支里是 1700 行单文件 HTML，要拆模块；专注状态跨页面存活 |
| `cpl-pyrun` | 卡在宿主 ↔ Python 侧的转发协议与 Windows 路径编码，不在我们的接口上 |
| `cpl-qqbot` | 官方 bot 协议、断线重连、消息去重都在插件里；`chat.write` 的首个真实用户，风险面最大 |

押后的是**示例**，不是接口：`chat.write`、`prompt`、`secrets` 在 P1 就已经开好并有测试，
这三个插件到了 v1.1 只是"写插件"，不再等宿主。

## 4. `cpl-mini-phone` 是什么（调研结论）

issue 评论第 7 条的原话是：「注册独立 WebView、本地工具，复刻部分小手机功能」。
仓内**无先例**（三个存档分支 `git grep lockscreen|dialer|appcatalog|virtual_phone` 零命中，
exp 分支也没有这个样例）。外部唯一同名成熟产品是 `jiuyi777/xiao-shouji`：一个围绕角色聊天的
**虚拟手机**（桌面 / 锁屏 / 通知中心 + 微信 QQ 式聊天 / 角色卡 / 日记 / 相册 / 小剧场），
Web 技术栈 + 手机壳——与 `workspace` 槽的隔离 WebView 一一对应。

**所以它的定位是"演自己的世界"，不是宿主会话的镜像**：`chat.read` 冻结为只给计数与用量、
`events` 不带正文，镜像根本做不到；要"替用户说话"那是 qqbot 的活。

v1 做：

1. **手机壳 + 4 个 App**：聊天（微信式）/ 联系人（= 角色卡，内置 JSON 种子可编辑可导入）/
   便签或日记 / 设置。数据全在插件 `storage`，AI 通过 3–4 个**本地工具**读写。
2. **锁屏与通知中心在页面里自画**，`notify` 只在真有新事件时弹一条真通知——它正好验
   "notify 除 icon 外不可定制"这条边界。

v1 不做（每一项都对应宿主**没有**的能力，做了等于先给宿主加 5–6 个能力）：

| 不做 | 原因 |
| --- | --- |
| 拨号 / 短信 / 真实通话、系统通讯录、传感器、相册、音乐、小剧场、生图 | 宿主无这些能力；沙箱内也拿不到。v1 的"来电"是纯计时 UI + 一条记录 |
| 镜像宿主真实会话 | 会推翻 `chat.read` 的冻结；分工上归 qqbot |
| 「页面点击 → 通知 Lua → 叫醒模型」三方回调 | 桥里没有"页 → Lua"通道——这正是跳棋押后的同一块未知量。若确要，两者**共用一个 PR 造一座桥**，不要两处各造 |
| 「关掉应用也响」 | 没有真后台（`follow-ups.md` §4），承诺了就是假承诺 |

**前置依赖**：`workspace` 槽在移动端要能 `Navigator.push` 全屏（`r5-slot-contract.md` §2 已列为改造项）。

**一个想请你确认的点**（不影响排期，影响做法）：小手机是 `xiao-shouji` 那种虚拟手机，
还是只要一个"手机形状的页面"？按前者做，后者是它的子集；按后者做，前者要返工。

## 5. 要你点头的一件事

**v1 就发这 6 个（hello / token-ratio / new-words / abyss / checkers / mini-phone），
接口在 P1 全部开到位**，可以吗？
