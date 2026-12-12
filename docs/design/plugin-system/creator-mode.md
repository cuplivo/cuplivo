# Creator Mode：让模型自己写插件

> issue 第 6 条「本地工具添加 Creator Mode 套件（工具、系统提示词）」。
> 试验分支里已经有一版（`assets/skills/plugin-creator/SKILL.md`，8.1 KB）；
> 本页按新方向（GenUI + 前置库 + 槽位）更新契约。

## 1. 它是什么

**它是「本地工具」里的一个开关，不是一个页面、也不是一个对话模式。**
打开之后，这位助手多两样东西：一段造插件的提示词（注入到系统提示）、四个管理工具。
关掉之后两样都消失，**上下文里不留任何痕迹**——这是它和「新建一个 Creator 助手」的根本差别：
它完全复用主体（同一位助手、同一个会话、同一套模型与工具），只是临时多会一点东西。

开关的位置与既有本地工具一致：**助手 → 编辑助手 → 本地工具 → 插件创造**
（`assistantEditPageLocalToolsTab` 那个列表）。

| 工具 | 参数 | 做什么 | 副作用 |
| --- | --- | --- | --- |
| `plugin_check` | `manifest`（对象）、`script`（Lua 全文） | 清单校验 + 在沙箱里 `load()` 一次 + 跑一次 `init` | 无（不落盘） |
| `plugin_try` | `manifest`、`script`、`op`、`args` | 在沙箱里真跑一次槽位渲染或工具调用，返回渲染结果/错误 | 无（数据写进临时 store，用完即弃） |
| `plugin_logs` | `pluginId` | 取该插件最近的日志（环形 200 条） | 无 |
| `plugin_install` | `manifest`、`script` | 走正常安装路径：写目录 → 授权卡 → 用户确认 → 启用 | **必须用户点确认** |

`plugin_install` 不接受"跳过授权"。模型可以描述会请求哪些能力，但不能替用户同意。

## 1.5 用户看到的三屏

图在 `rounds/u-creator-kit.html`（rev3）。

1. **本地工具列表里就一行**，不单独分组：`插件创造 / 让助手写、验、装插件。`
   （副标题不再解释"关掉后怎样"——那是实现，不是用户要读的话。）
2. **另一个入口是输入框的工具箱**：那次对话能用哪些工具，就在这里开合；插件创造与
   「询问用户」等并列。
3. **装的时候不弹自定义卡片**：`plugin_install` 调 [`ToolApprovalService`]，
   权限列表与 **√ / ×** 两个按钮渲染在**这张工具卡的展开态**里，和沙箱工具、MCP 工具同一套
   （按钮是既有形状，不新造文案）。
   请求挂在 `(conversationId, toolCallId)` 上，用户离开会话再回来，卡还在、还能批。

### `plugin_try` 显示什么

工具的返回值只能是文本。宿主拿到插件返回的 GenUI 源后**用同一个解析器把它拍平**成一行字
（`峰时 · 1.2M tok · 缓存 38%`），作为工具结果回给模型和用户——**不在聊天里渲染 GenUI**，
那需要一套聊天内渲染插件页面的基建。真东西等装完在看页脚/面板时看。

[`ToolApprovalService`]: ../lib/features/home/services/tool_approval_service.dart

## 2. 提示词要点（skill 的内容骨架）

1. **先定结果**：用户要看到什么/做什么。只问一个真正会改变实现的问题（数据源、密钥、刷新频率）。
2. **写最小版本**：一个槽位函数或一个工具函数；不写设置页、不做多面板、不留占位选项。
3. **`description` 要短**（≤80 字符，和 skill 的 description 一个口径）：一句话说清"它能做什么"，
   不是"它怎么实现"。它是列表里名字下面那行字（U1），写长了会被截断。
   反例：`会话页脚 · 每 60 秒刷新 · 读取 usage.summary`；
   正例：`独立的用量监控、token 分布比例、峰谷显示`。
4. **能力最小化**：清单里只声明真正用到的；`http.allow` 只写确切的域名。
5. **三步验证**：`plugin_check` → `plugin_try` → 才 `plugin_install`；
   每次只修它报出来的那条，不要顺手重写。
6. **装完告诉用户**：面板在哪、怎么删、数据存在哪。

## 3. 与试验分支版本的差异

| 项 | 试验分支 | 本系统 |
| --- | --- | --- |
| 界面词汇 | 11 节点（`column/text/stat/…`） | GenUI 组件名（`Column/Text/Metric/Progress/…`） |
| 产出界面 | `cuplivo.ui.footer(tree)` 主动写 | 渲染函数 **return** 一棵表，由前置库转源 |
| 槽位 | 只有 footer + workspace | 11 个槽位，清单里声明 |
| 能力 | 5 个 | 16 个（含 `chat.read/chat.write/events/notify/secrets/theme`） |
| 清单字段 | `panel` + `ui` | `contributes.slots` + `ui` |

## 4. 安全边界

- `plugin_check` / `plugin_try` 都在**一次性 isolate** 里跑，超时即杀；不写用户数据目录。
- `plugin_try` 的 store 用内存实现，避免模型反复试写把 `data/` 弄脏。
- 模型写出来的 `http.allow` 会原样出现在授权卡上——**用户看到的是模型写的域名**，
  所以 skill 里要求它必须解释这个域名是干什么的。
- `plugin_install` 之后，插件与手写的插件**完全同权**；不因为是模型写的而放宽。

## 5. 验收

| 场景 | 期望 |
| --- | --- |
| 用户说"给我做个页脚显示每日用量" | 模型写最小清单 + 一个渲染函数，`plugin_check` 通过，`plugin_try` 出图，`plugin_install` 弹授权卡 |
| 脚本有语法错误 | `plugin_check` 返回带行号的错误，模型只改那一行 |
| 运行时读未授权能力 | `plugin_try` 返回 `denied`，模型改清单或改逻辑，不会拿到数据 |
| 模型想"直接装" | `plugin_install` 仍走授权卡，工具不提供跳过参数 |
| 装完用户要删 | 设置→插件里卸载，数据默认保留 |
