# R6｜v1 范围：首发交付哪几个样例

> issue 列了 9 个 `cpl-` 样例，并说「可玩性随接口非线性增长，不要砍太多功能」。
> 但"不砍功能"不等于"同一个版本发完"。本轮定的是**首发范围**，不是长期范围。
>
> **前提已变**：能力表已按 A 冻结为 16 个（含 `chat.write` 与 `theme`），所以下表里
> 没有任何一个样例再被"接口没开"卡住——卡住的只有工作量与未知量。

## 1. 9 个样例的真实成本

| # | 样例 | 用到的槽位/能力 | 难度 | 卡在哪 |
| --- | --- | --- | --- | --- |
| 1 | `cpl-token-ratio` | `sidebar.footer`、`chat.read`、`usage`、`storage` | **低** | 已在探针里端到端跑通 |
| 2 | `cpl-reading-mode` | `chat.message.actions` | **低** | 需要知道 v3 的阅读模式到底改了哪些排版（见 §4） |
| 3 | `cpl-new-words` | `selection.actions`、`panel.page`、`chat.read`、`net` | 中 | 查词数据源（离线词典 / 在线 API）没定 |
| 4 | `cpl-abyss` | `theme.tokens` | 中 | 要先把主题闭包拆成 `themeDecorators` |
| 5 | `cpl-personal-track` | `workspace`、`notify`、`storage` | **高** | 试验分支里是 1700 行单文件 HTML，要拆模块；专注状态要跨页面存活 |
| 6 | `cpl-mini-phone` | `workspace`、`tools` | 高 | 复刻"小手机"要宿主侧的本机能力（通知、联系人？）——边界未清 |
| 7 | `cpl-chinese-checkers` | `chat.webview`、`tools`、`events` | 高 | WebView ↔ Lua ↔ 工具三方回调链路 |
| 8 | `cpl-qqbot` | `composer.actions`、`chat.write`、`net` | **高** | 官方 bot 协议、断线重连、消息去重都在插件里 |
| 9 | `cpl-pyrun` | `tools`、`prompt`、`net` | **高** | 协议转发（宿主 ↔ Python 侧）、Windows 路径与编码坑 |

前三个加一个 `cpl-hello` 就能证明整条链：页脚、动作、面板、工具、存储、权限。

## 2. 方案 A｜首发 3 个 + hello

- 首发：`cpl-hello`（内置，什么都不做，只证明能装能渲染）、`cpl-token-ratio`、
  `cpl-new-words`、`cpl-reading-mode`。
- 覆盖的接口：`sidebar.footer`、`selection.actions`、`chat.message.actions`、`panel.page`、
  `tools`、`storage`、`chat.read`、`net`。
- 后 6 个在 P3/P4 按上表顺序做，每个单独可发布。

**代价**：issue 里"个人看板 / 小手机 / 跳棋"这些最有观感的样例，第一版看不到。

## 3. 方案 B｜同一版本发完 9 个

- 9 个全部做完再发，分批提交但只有一个 release。
- 覆盖 issue 全部条目，包括 `chat.webview`、`theme.tokens`、`chat.write`、`notify`。

**代价**：分支要活很久（按上表，4 个高难度样例各自都有独立的未知量）；
中间任何一次 rebase 都要重放这么多新文件；而且前 3 个样例早就可用了，却被压着不发。

## 4. 阅读模式：v3 的源码找到了（`origin/archive/v3.2.1`）

`lib/features/chat/pages/reading_mode_page.dart` 在这个存档分支上，读完可以确定它不是"排版微调"，
而是一个**独立的全屏页面**：

- 打开方式：对单条长回答进入一个 `Scaffold`，AppBar 有返回、复制全文、字号 −/＋（显示当前值）；
- 字号 14–24、步长 2、默认 18，持久化在 `reader_font_size_v1`（`settings.readerFontSize`）；
- 正文把系统文字缩放**再乘以** `字号/18`，行高 1.75，左右留白 20、上下 12/32，
  内容居中且**限宽 720**；选择区放在滚动视图内部；正文用 `MarkdownWithCodeHighlight` 渲染
  `messageVisualContent(message, assistant)`（与气泡同一份去思考内容）。

**这对插件模型是个坏消息**：它不是"给消息按钮加一个动作"就能复刻的——
全屏路由、AppBar 里的字号控件、720 限宽与 1.75 行高，都不是 `chat.message.actions` 能表达的。

三种处理方式（§5 里选一）：

| | 做法 | 代价 |
| --- | --- | --- |
| A | **阅读模式留在宿主**（把 v3 那个页面移植回来，不改插件），示例换成别的 | 它就不再是"插件示例"；但用户拿到的阅读模式是**原版**，不是仿制品 |
| B | 用 `panel.page` + GenUI 的 `Markdown` 节点做一个近似版 | 字号/限宽/行高都由主题固定，做不到 720 与 1.75；复制全文要插件自己做 |
| C | 用 `workspace`（隔离 WebView）自己渲染 | 排版能完全还原，但要在 HTML 里重写 markdown 渲染，丢掉代码高亮/公式 |

我倾向 **A**：阅读模式是"宿主能力"而不是"插件能玩的花样"，把它做成插件的仿制品反而降低体验；
而插件示例的位置让给更能展示接口的东西（例如 `cpl-mini-phone` 或 `cpl-chinese-checkers`）。

## 5. 要你定的两件事

1. 首发按 **A（3 个 + hello）** 还是 **B（9 个一起）**？
2. §4 的阅读模式按 **A（留在宿主）/ B（GenUI 近似）/ C（WebView 复刻）** 哪一种？
