# E3｜插件创作工具：给模型的一套小工具

> **状态：已实现（2026-12-11）。** 定过的照办：`rounds/decisions.md` 的 **U-Creator（rev3）**——
> 本地工具列表里一行开关、`plugin_install` 走既有 `ToolApprovalService`、`plugin_try`
> 返回宿主拍平后的一行文本、四个工具关掉后与提示一起消失。
> 落地在 `lib/features/plugins/creator/`（四个 schema、服务、安装审批、拍平、提示），
> 开关行在助手的本地工具页；本页记录设计，实现时与下面不同的小处已在文中改齐。

## 0. 一句话

打开开关后，这位助手多四个工具和一段提示：**新建插件 → 写文件 → 试一下 → 装进 Cuplivo**。
四个工具共用一个草稿目录；草稿不在 `<appData>/plugins/` 里，所以列表、`refresh`、同步、
备份都看不见它。只有最后一步会弹卡，卡上的权限就是清单里写的能力。

## 1. 四个工具

工具名是写给模型看的 ASCII，括号里是用户/模型都能懂的人话。四个都属于**本地工具**，
由同一个开关 `plugin_creator` 一起开关（见 §5）。

### 1.1 `plugin_new`（新建插件）

| | |
|---|---|
| 参数 | `from`: 已装插件的 id（改它时用，见下）；或 `template`: `footer` \| `panel` + `id`: 插件 id（小写、连字符，≤64）+ `name`: 显示名（新插件）。两种形状都不 required，由服务端拒绝「都没给」 |
| 返回 | 一行 JSON：`{"draftId":"d-4f2a9c1e","id":"daily-tokens","template":"footer","path":"/plugins/.drafts/d-4f2a9c1e","files":["plugin.json","main.js"],"next":"write_file"}`；`from` 形状是 `{"draftId":"d-4f2a9c1e","id":"cpl-othello","from":"cpl-othello","path":"/plugins/.drafts/d-4f2a9c1e","files":["main.js","plugin.json","ui/index.html"],"next":"read_file"}` |
| 副作用 | 在草稿根下建 `<draftId>/`，写入模板文件（或复制已装副本的代码）；同一会话里同一插件 id 的旧草稿会被整个替换 |

模板只有两份，都是「能跑的最小版本」：`footer`（清单 + 一个 `render` 返回一行文字）、
`panel`（清单 + 最小 `main.js` + `ui/index.html`，页面里用 `--cpl-*` 上色）。
**所谓「读模板」就是这一步**：模型不背清单字段，宿主把可用的最小样板读出来落成草稿，
模型只改内容。版本号从 `0.1.0` 起；`description` 先放一句占位，模型必须改成 ≤80 字符的一句人话。

**改一个已装插件**：`plugin_new {"from":"cpl-othello"}` 把 `<plugins>/cpl-othello/` 的代码
（`plugin.json`、入口、`ui/`、图标……）复制进草稿，`id` 与 `version` 保持不变；`data/`、
`.install.json`、`.trash`、`.superseded` 以及其它点开头的宿主文件不复制——数据留在已装副本里，
由安装时的「代码整体替换、`data/` 原地保留」接管。源目录先按安装同一套规则校验
（`plugin.json` 可读、清单通过、入口文件存在），不是可运行的插件就回一行 `error · …`。
之后照常改草稿、`plugin_try`，最后 `plugin_install`：**整个流程只有安装那一次授权卡**，
`.install.json` 重新基线化，列表里的「已修改」随之消失。写 `/plugins/<id>/` 里的文件才会
逐个问用户，所以改插件不要在已装目录上动手。

调用示例：

```json
plugin_new {"template":"footer","id":"daily-tokens","name":"每日用量"}
→ {"draftId":"d-4f2a9c1e","id":"daily-tokens","template":"footer",
   "path":"/plugins/.drafts/d-4f2a9c1e","files":["plugin.json","main.js"],"next":"write_file"}

plugin_new {"from":"cpl-othello"}
→ {"draftId":"d-8b31c0aa","id":"cpl-othello","from":"cpl-othello",
   "path":"/plugins/.drafts/d-8b31c0aa",
   "files":["main.js","plugin.json","ui/index.html"],"next":"read_file"}
```

### 1.2 `plugin_write`（写文件）

| | |
|---|---|
| 参数 | `draftId`；`path`：`plugin.json` / `main.js` / `ui/index.html` / `icon.svg` 之一；`content`：完整文件内容 |
| 返回 | `{"path":"main.js","bytes":214,"lines":8}`，或 `error · …` |
| 副作用 | 只写这份草稿；写 `plugin.json` 时先跑一遍真正安装用的清单校验 |

校验失败原样返回验证器的话（"`footer` requires the `storage` capability"），模型照这句改。
每次写都会刷新草稿的 `updatedAt`；超过 64 KB/文件、6 个文件或 256 KB/草稿时拒绝，
并告诉模型上限——这是防「模型把整份文档倒进文件」的刹车。

调用示例：

```json
plugin_write {"draftId":"d-4f2a9c1e","path":"main.js",
  "content":"async function render(slot, inputs) {\n  var n = (await cuplivo.store('get', 'drawn')) || 0;\n  await cuplivo.store('set', 'drawn', n + 1);\n  return 'root = Text(text=\"Drawn ' + (n + 1) + ' times\", variant=\"caption\")';\n}"}
→ {"path":"main.js","bytes":213,"lines":5}
```

### 1.3 `plugin_try`（试一下）

| | |
|---|---|
| 参数 | `draftId`；`slot`: `sidebar.footer`（默认）/ `composer.header` / `composer.footer`；`inputs`: 可选对象 |
| 返回 | **一行文本**（见 §3）：`ok · …`、`error · …` |
| 副作用 | 无。草稿在一次性运行时里跑，`store` 用临时目录，结束后连运行时带数据一起删 |

超时上限 **10 秒**（见 §6.3）。页面型插件（`ui/index.html`）没有 GenUI 可拍平，
返回 `ok · page loaded ui/index.html · 12 ms`——页面好不好看只能装完在面板里看，
这一点在提示里也告诉模型。

`plugin_try` 把你给的 `inputs` 原样传给 `render()`，不会自动补会话键。清单槽位里的
`scope`（`conversation` 默认 / `global`）决定真实挂载时的行为：`conversation` 在
有会话时注入 `conversationId`/`conversationTitle` 并在切会话时作为新 surface 重画；
`global` 永不注入这两个键，切会话不重画、不 loading，状态跨会话保留。

### 1.4 `plugin_install`（装进 Cuplivo）

| | |
|---|---|
| 参数 | `draftId`（清单已经在草稿里，不再重复传） |
| 返回 | `installed · Daily tokens (daily-tokens) 0.1.0`，或 `denied · the user did not approve the install`，或 `error · …` |
| 副作用 | 用户批准后把草稿目录装进 `<appData>/plugins/<id>/`，`.install.json` 记 `source: "creator"`，然后删掉草稿 |

这一步**永远弹卡**（见 §6.1）：`ToolApprovalService.requestApproval` 直接请求，
不走 `ToolCallPermission.authorize` 的"整段对话全权访问即自动通过"的捷径。
请求挂在 `(conversationId, toolCallId)` 上——两个 id 在 `buildToolCallHandler` 里就有
（MCP 的 `permissionFor` 用的同一处），所以用户离开会话再回来，卡还在、还能批。
卡上列出这份清单真正要的东西——名字、id、版本、能力（本地化后的那 17 条名）、
`llm` 角色、`http.allow` 的域名；**不展示模型写的说明文字**，与 U2 授权卡同一口径。
卡片展开态按工具名走一个专用 body（复用 `pluginCapabilityLabel`），
√ / × 两个按钮沿用工具卡既有的那两个。

同名插件已安装时按 E1 的更新语义处理：代码整体替换、`data/` 原地保留、用户改过的副本进
`.trash`；卡上多一行「会替换 0.1.0」。`source: "creator"` 正好把 E2 留的那个值用上。

调用示例：

```json
plugin_install {"draftId":"d-4f2a9c1e"}
→ installed · Daily tokens (daily-tokens) 0.1.0
```

## 2. 草稿：在哪、怎么活

| 项 | 决定 |
|---|---|
| 目录 | `<appData>/plugin-drafts/<draftId>/`（`AppDirectories` 新增 `getPluginDraftsDirectory()`；与 `plugins/` 平级，**不在其下**） |
| draftId | 宿主生成的不透明 id：`d-` + 8 位小写十六进制。不由模型编，不来自路径或标题 |
| 元数据 | `<draftId>/.draft.json`：`{conversationId, template, pluginId, createdAt, updatedAt}`，不进同步、不进备份 |
| 归属 | 每个草稿属于创建它的那次对话；`plugin_write` / `plugin_try` / `plugin_install` 都核对 `conversationId`，别的会话拿到 id 也打不开 |
| 什么时候消失 | ① 装成功后立即删；② 同一会话里同一插件 id 再 `plugin_new` 时整份替换；③ 每次创建新草稿时清理：超过 7 天、或总草稿数超过 20（先删最旧）、或同一会话超过 3 份（先删最旧）；④ 用户在安装卡上点 × 不删——草稿留着让他改完再试 |
| 列表/同步 | 草稿永远不在 `plugins/` 下，`PluginCatalog.scan()` 看不到，`PluginProvider.refresh()` 数不到，`PluginDirectorySync` 也不会带走——这是"绝不出现在插件列表里"的结构性保证，而不是靠过滤 |

为什么不做「装完保留一份」：插件目录里的那份就是成品；留两份只会让人分不清改的是哪一份。
为什么按会话隔离：同一台设备上两个对话同时让模型造插件时，不该互相覆盖草稿。

## 3. `plugin_try` 的一行里放什么

宿主拿到插件返回的 GenUI 源后，用**槽位同一个解析器**（`UiSurfaceController`）解析，
再读同一份 resolved 值（`controller.nodes`）抽出可读文本——`Text`/`Markdown` 的 `text`、
`Metric` 的 `label value unit`、`Badge` 的 `text`、`Callout` 的 `title` 或 `text`、
`Section` 的 `title`，按树序。这几类就是页脚能用的文字节点；表格、图表折不出文字，
不硬造。折成 ` · `，截到 200 字符（超出加 `…`），最后拼一行：

```
ok · <拍平文本> · <耗时> ms
```

失败各有前缀，模型一眼就能分开：

```
error · the draft did not draw "sidebar.footer" within 10s
error · render is not defined
denied · "theme.apply" is not granted in a dry run
```

- 解析失败（未知属性、少 required、超预算）：`error · line 1: unknownProperty (colour)`——
  行号是**作者自己文件**的行号（宿主加的协议头已减掉），诊断码沿用界面那套。
- 页面型插件没有 GenUI：`ok · page loaded ui/index.html · 12 ms`——
  页面好不好看只能装完在面板里看，这一点在提示里也告诉模型。
- 一行里的 `<耗时>` 是试跑总耗时，给模型判断"是不是太慢"用，也给用户一个数字。

一个完整的成功 + 失败例子：

```
plugin_try {"draftId":"d-4f2a9c1e","slot":"sidebar.footer"}
→ ok · Drawn 1 times · 48 ms

plugin_try {"draftId":"d-4f2a9c1e","slot":"sidebar.footer"}
→ error · render is not defined · 31 ms
```

失败后模型只改报出来的那一处（提示里写死），不要整份重写——省 token，也少引入新错。

## 4. 提示注入写什么、多长

一处静态常量，不是资产文件：`lib/features/plugins/creator/plugin_creator_prompt.dart` 的
`defaultPluginCreatorPrompt`（用户可用 `SettingsProvider.pluginCreatorPromptOverride` 整段替换；
原因：资产要过 `pubspec.yaml` 与 `builtin/index.json` 两道清单，一段提示不该再欠一次账）。
注入点在 `MessageBuilderService` 里、`injectSkillsPrompt` 旁边：同一个 `_appendToSystemMessage`，
`ContextSource` 加一个 `pluginCreator`，只在开关打开时出现。

内容按「能做什么 + 一个能跑的例」组织，不抄整份 GenUI 协议（那是几份文档、上万字符的技能，
模型读不完也用不上）。**实际英文提示 5 253 字符 / 699 词，按 4 字符/token 估 ≈ 1 315 tokens**，
比把 GenUI 技能整套塞进去小一个量级。`plugin_new(from:)` 那一段是新插件与「重开已装插件」共用
的入口：草稿、`/plugins/<id>/` 与安装卡三者的关系都在这里说清。正文如下（`plugin_creator`
标签是注入边界）：

```text
<plugin_creator>
You can write a Cuplivo plugin: a small folder the user installs without rebuilding the
app. Make one small thing work, then install it.

Workflow: plugin_new -> read_file/write_file/edit_file -> plugin_try -> plugin_install.
To change a plugin that is already installed, start with plugin_new(from: "<id>"): it
copies the installed code into a draft with the same id and version. Edit the draft, not
/plugins/<id>/: one plugin_install at the end is the only approval, and it replaces the
installed code while keeping its data. The draft folder is /plugins/.drafts/<draftId>;
installed code is /plugins/<id>. Reading installed code needs no approval; writing it asks
the user on every file. Fix only what plugin_try reports, then try again.
Editing installed code does not take effect by itself:
tell the user to tap Reload on that plugin's row, or close and reopen its panel/page.
Never say a change is already live. plugin_install shows every capability you declared, so
declare only what you use.

What works (no more):
- Slots: "sidebar.footer", "composer.header" (above the input) and
  "composer.footer" (below it). Optional slot "scope" is "conversation" (default:
  calls render(slot, {conversationId, conversationTitle}) when open, omits both
  when not, and redraws on a switch) or "global" (no conversation keys, no
  redraw/loading on a switch; keeps its state). cuplivo.ui.invalidate(slot) only
  works for these three session slots (same plugin+slot at most once per 2s);
  cuplivo.ui.open_panel() opens your page where the host offers an opener and
  you declared a page (else it is refused with a readable error).
- Page: ui/index.html + "panel" or "workspace" (full window).
- Calls: cuplivo.log, clock, context, store(get|set|delete|list,key,value); after install
  llm.generate, theme.apply, tool.reply. context() is read-only {conversationId,
  conversationTitle, callId, anchor, params, locale}; params is the tool result. A tool
  declared with `wait: "user"` stays open until cuplivo.reply(payload), and that payload
  becomes its result.
- Events: cuplivo.events.subscribe("generated") (JS cuplivo.on) delivers one per finished
  assistant message; declare "events" and "usage". Payload: usage input/output/cacheRead/
  cacheWrite/total, provider/model/assistant/conversation names. With "chat.read" also
  content.user/content.assistant; without it no text. Handlers are called without awaiting
  their promise; after any await work, call cuplivo.ui.invalidate(slot).
- Never use: http, ui.footer, providers.list, providers.balance, usage.summary, chat.count,
  chat.send, chat.rewrite, notify.show, secret.has, secret.set. Declaring one does not
  add its kind.
- plugin_try runs only log, clock and store; everything outbound or token-spending is denied.

plugin.json (minimum):
{"schema":1,"id":"daily-tokens","name":"Daily tokens",
 "description":"Today's tokens in one footer line","version":"0.1.0","runtime":"js",
 "entry":"main.js","capabilities":["footer","storage"],
 "contributes":{"slots":[{"slot":"sidebar.footer","scope":"global","refresh":{"visibleEverySec":60}}]}}
Rules: id is lowercase words with dashes; description is one line under 80 characters; a page
needs "ui":"ui/index.html" and exactly one of panel/workspace; llm needs
"llm":{"roles":[{"id":"short","title":"Short answer"}]} plus the llm capability.

main.js contract:
async function render(slot, inputs) { return 'root = Text(text="hi")'; }
render returns GenUI declarations as one string; the host adds the protocol header. One
declaration per line, id = Component(prop=value, ...); declare root first, forward references
are fine. Strings use double quotes. Components you can use: Column, Row, Section, Divider,
Text, Markdown, Metric, Badge, Callout, DataTable, Chart. Keep the tree small: one or two
nodes.

A complete example:
async function render(slot, inputs) {
  var drawn = (await cuplivo.store('get', 'drawn')) || 0;
  drawn = drawn + 1;
  await cuplivo.store('set', 'drawn', drawn);
  return 'root = Text(text="Drawn ' + drawn + ' times", variant="caption")';
}

Page plugins: the entry is inlined into ui/index.html; draw your own HTML/CSS, colour
it with var(--cpl-bg), --cpl-card, --cpl-fg, --cpl-sec, --cpl-line, --cpl-ok, --cpl-warn,
--cpl-error, --cpl-primary. Inline every script and style: external scripts are blocked.
--cpl-text-scale is the host's text scale; multiply font sizes by it, do not compute it.
Listen for "cuplivo:panel-open" to refresh when the panel becomes visible.

Rules:
- Write the draft with write_file and edit_file; read_file returns numbered lines.
- One thing well: no settings page, no second view, no placeholder options.
- Ask at most one design question.
- Test before installing; plugin_try names what failed.
- After install, say where it appears and how to remove it.
- Plugins are experimental: the host interfaces they use change between Cuplivo
  versions, so a plugin can break after an update. Say so when you install one.
  If the user reports a plugin that used to work failing after an update, assume
  the interface moved before you assume the plugin is wrong: repair it with the
  rules above for this version, and tell the user what you changed.
</plugin_creator>
```

**不写进提示的东西**（写了就会把上下文撑大）：21 个组件的完整属性表、表达式语法、
函数列表、`selection.actions`、同步规则、安装记录的字段。需要更多词汇时，模型可以问用户
或读 `visualize` 技能（如果这位助手装了它）；提示里不假装有那条路。

## 4.1 `selection.actions` 的页面输入

选择动作渲染 `selection.actions` 时，页面的 `inputs` 是：

```json
{"text": "选中的文字", "action": "清单里的 action id", "slot": "selection.actions"}
```

`action` 是同一个插件区分两个动作的唯一字段；只传 `text` 时，「查词」和「查词源」会得到同一个页面。字段说明见 [`selection-actions-input.md`](selection-actions-input.md)。

## 5. 开关关掉之后

开关就是 `Assistant.localToolIds` 里的一个 id：`LocalToolNames.pluginCreator = "plugin_creator"`。
它一处写、三处读，关掉后三处一起消失，没有任何一条走旁路：

| 闸门 | 位置 | 关掉后的行为 |
|---|---|---|
| 工具定义 | `LocalToolsService.buildToolDefinitions` 的 `LocalToolNames.all` 循环 | 四个 schema 一个都不进请求，模型看不见 |
| 提示 | `MessageBuilderService` 的注入函数 | 系统提示里没有 `<plugin_creator>`，上下文零残留 |
| 执行 | 工具处理器 | 历史里残留的旧调用被拒（`tool_disabled` / 未知工具），不会误跑 |

方法签名允许"关掉后什么都不注册"：`buildToolDefinitions` 已经按 `enabled.contains(id)` 过滤，
提示注入函数第一行就是 `if (!assistant.localToolIds.contains(...)) return false`，
处理器复用本地工具现有的"未启用即 `null`"约定。三条都在既有的 choke point 上，
所以不存在"工具藏起来了但还能被历史调起来"的缝。

草稿**不随开关删除**：关掉再打开，同一个会话里没装完的草稿还在（7 天/20 份/每会话 3 份的
清理规则照旧）。这是有意的——关开关不该等于丢弃用户正在做的事。

## 6. 风险

### 6.1 模型写的插件会要 `http` / `llm`：装的时候怎么让用户看清

- **永远弹卡**：`plugin_install` 直接 `requestApproval`，不经过"整段对话全权访问"的自动通过。
  即使用户在这个会话里开了全权访问，装插件仍然要再点一次——能力是给插件的，不是给这次对话的。
- **卡上只有解析出来的事实**：名字、id、版本、能力（`pluginCapabilityLabel` 的本地化句子）、
  `llm` 角色标题、`http.allow` 的域名，以及"会替换 0.1.0"（如有）。不显示模型写的说明、
  不显示"这个插件很安全"之类作者文字（U2 的口径）。
- **试跑不代替授权**：`plugin_try` 的网络、模型、密钥、通知、聊天读写能力一律在网关拒绝
  （见 6.2），所以模型不能靠"试一下"先联网或先花 token。

### 6.2 `plugin_try` 的权限：能跑，但只跑本地的部分

试跑时构造的 `PluginCapabilityGate` 带一个 `grantedCapabilities: {storage}`：清单声明的其余能力
（`http`、`llm`、`providers`、`usage`、`chat.read`、`chat.write`、`events`、`notify`、`secrets`、
`theme`、`tools`、`background`）在网关直接返回可读的 `denied: "…" is not granted in a dry run`；
文档的 `connect-src` 同时被强制为 `'none'`（`allowNetwork: false`），所以就算网关将来实现了
`http`，试跑也连不出去。`log` / `clock` 本来就不需要能力，`store` 用临时目录、结束即删。
代价：依赖 `http` 或 `llm` 的插件试不出真实效果，只能装完再验；这是拿"不替用户联网"换的，
写在提示的 "what works" 里，模型不会假装试过。

### 6.3 模型可能写出死循环

- 每个 `plugin_try` 的总预算是 **10 秒**（`PluginWebRuntime` 默认 20 秒是按槽位渲染定的，
  试跑显式传 10 秒），`renderDraft` 外面还有一层同样的 deadline：到点一定走 `finally`，
  `unmountView` 掉那个一次性 WebView——JS 死循环没有别的打断办法，销毁引擎是唯一可靠的 kill。
- 宿主调用本身还有 8 秒的桥超时（`withTimeout`），所以"一直 await"也会在 10 秒内收口。
- 超时返回一行 `error · the draft did not draw "sidebar.footer" within 10s · N ms`，不重试、不排队；
  只清掉一次性运行时和临时 store，草稿保留（模型/用户可以接着改）。
- 试跑**不进运行时池**：它不占常驻的 6/3 个位置，也不把草稿 id 塞进池；一次一个一次性页面，
  结束（含超时）即销毁。已装插件的池规则不受影响。

### 6.4 其它

- **token**：提示只在开关打开时出现（≈770 tokens）；`plugin_try` 与 `plugin_write` 都只回一行；
  草稿大小有上限，模型没法用一次写入把几万 token 塞进文件再读回来。
- **写坏东西**：`plugin_write` 只允许四个路径；`plugin.json` 当场过安装同款校验；
  `main.js` 没有 JS 语法检查，语法错误由 `plugin_try` 报出来——这是 WebView 能给的最早信号。
- **页面型插件看不见**：试跑只能确认页面加载成功，不能截图或拍平；提示里明说，用户装完自己看。
- **卸载与数据**：与手装插件完全同权；卸载默认保留 `data/`（E1 的决定），创作没有特例。

## 7. 落地顺序

1. **服务层**：草稿目录 + `plugin_new/plugin_write` 的校验（不碰 UI，可单测）。
2. **试跑**：一次性运行时 + GenUI 拍平 + 10 秒 kill（依赖 `PluginWebClient.documentFor`
   支持"从草稿目录合成文档"，这是唯一需要动插件运行时代码的地方）。
3. **安装**：安装卡 + `requestApproval` + `PluginCatalog.install(source: "creator")`。
4. **开关与提示**：`LocalToolNames` 一项、设置行、注入函数、`ContextSource` 一项。
5. **测试**：草稿不出现、关掉后三处都消失、试跑超时、拒绝安装后草稿仍在、同名更新。

> 2026-12-11 已按这个顺序落地，每步一个提交：草稿与服务层、试跑与拍平、安装与卡、
> 开关与提示。第 2 步对运行时的改动是新增 `renderDraft`（不进池）与 gate 的
> `grantedCapabilities`，没有改已装插件的渲染路径。

## 8. 验收（照 U-Creator 的口径）

| 场景 | 期望 |
|---|---|
| "给我做个页脚显示今天的 token 用量" | 模型新建 → 写 → 试跑出一行 → 安装卡列出 `storage`/`footer` → 同意后页脚出现 |
| 清单少了能力 | `plugin_write` / `plugin_try` 原样返回验证器那句，模型只改那一行 |
| 插件想联网 | 试跑返回 `denied · "http" is not granted in a dry run`；安装卡上 `http.allow` 的域名可见 |
| 模型写死循环 | 10 秒后 `error · the draft did not draw "sidebar.footer" within 10s`，运行时被杀，草稿还在 |
| 用户点 × | 没装、草稿还在，可以改完再装 |
| 关掉开关 | 四个工具与提示都不在上下文里；历史里的旧调用被拒；草稿还在 |
