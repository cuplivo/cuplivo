# R4｜清单与授权：在试验分支的清单上扩能力

> 起点是试验分支已经跑通的清单（严格校验、能力加载时冻结、工具名 `plg__` 发布）。
> 本轮决定：为了 issue 那 9 个样例，**加什么、不加什么**，以及安装时怎么授权。

## 1. 现在的清单（试验分支，原样保留的字段）

```json
{
  "schema": 1, "id": "ds.hu.token-quota", "name": {"en":"Usage monitor","zh":"用量监控"},
  "version": "0.1.0", "api": 1, "runtime": "lua", "entry": "main.lua",
  "icon": "icon.svg", "ui": "ui/index.html",
  "capabilities": ["workspace","storage","providers","usage","background","footer"],
  "backgroundIntervalSeconds": 60,
  "http": {"allow": ["api.deepseek.com"]},
  "tools": [{"name":"usage_report","description":"…","parameters":{},"approval":true}],
  "settings": [{"key":"apiKey","type":"secret","label":{"zh":"API 密钥"}}]
}
```

校验规则（安装时一次，加载时不再信任文件）：schema/api 版本、id 形状、
`entry` 必须是插件目录内的相对路径（拒绝 `..`、绝对路径、符号链接）、
能力不重复且在已知集合内、工具名 `^[a-z][a-z0-9_]{1,63}$` 且不与内建/MCP 发布名冲突、
`settings` 的 key 唯一且类型在五种内、`secret` 只能出现在 `settings`。

## 2. 要加的字段

```json
{
  "contributes": {
    "slots": [
      {"slot": "sidebar.footer", "refresh": {"onOpen": true, "visibleEverySec": 60}},
      {"slot": "selection.actions", "actions": [
        {"id": "lookup", "title": {"zh": "查词"}, "icon": "book.svg"}
      ]},
      {"slot": "panel.page", "title": {"zh": "生词本"}},
      {"slot": "workspace", "title": {"zh": "用量详情"}}
    ]
  },
  "prompt": [{"id": "creator-mode", "text": "…"}],
  "theme": {"boldColor": "#7aa2f7", "bubblePadding": 12}
}
```

- **`contributes.slots`**：插件在哪些槽位出现。动作类槽位顺带声明动作表
  （`id/title/icon`），这样菜单不用叫醒插件就能组装。
- **`contributes.slots[].refresh`**：替换现在解析了却没人读的 `panelVisibleEverySec`
  与 `panelTitle`（盘点矛盾 #6）——刷新策略按槽位声明，宿主统一执行。
- **`prompt`**：往系统提示词追加片段（cpl-pyrun 的 Creator Mode、cpl-qqbot 的人设）。
- **`theme`**：`theme.tokens` 槽位的内容（cpl-abyss）。

**不加的**：`runtime` 字段现在只接受 `lua`（试验分支拒绝 `wasm` 却每次都在跑 `lua.wasm`，
盘点矛盾 #3 就在这）；等真有 wasm 模块路径再放开。

## 3. 能力：从 10 个到 16 个

保留试验分支的 10 个：`tools panel settings storage http workspace providers usage background footer`。

新增 6 个，每个都必须说清"谁要、强制点在哪"：

| 能力 | 作用 | 强制点 | 谁要 |
| --- | --- | --- | --- |
| `chat.read` | 读当前会话消息与逐条用量 | 只给摘要与计数，不给完整原文以外的字段 | cpl-token-ratio、cpl-new-words |
| `chat.write` | 拦截用户发出 / 追加助手回复 | 每次拦截都过同一个钩子；可拒绝、可改写 | cpl-qqbot |
| `events` | 订阅消息/生成/会话事件 | 白名单事件名，未列出的一律不投递 | 全部 |
| `notify` | 本地通知 | 走现有 `NotificationService`，插件不能自定义 icon 以外的样式 | cpl-personal-track |
| `secrets` | 命名空间化密钥（设备本地） | 只回 `{has:true}` 给沙箱，值永不进 Lua | cpl-token-ratio |
| `theme` | 提交主题 token | 白名单 token 名，值做类型与范围校验 | cpl-abyss |

**不开**：子进程、任意文件系统、宿主 DB 直连、原生窗口、宿主私有 widget。

## 4. 授权：安装时一次，运行时不打扰

1. 安装卡片按**人话分组**列能力（不是字段名）：「会读你的对话内容」「会连接 api.deepseek.com」。
2. 用户可逐项关闭；被关掉的能力运行期一律 `denied`，插件收到可读错误而不是崩溃。
3. 运行期不再弹窗——唯一例外是 AI 工具调用，沿用现有逐次审批卡与会话级 `ToolPermissionMode`。
4. 授权结果落 `plugins/registry.json` 的 `grants`，不进 DB。
5. 升级时：已授权的能力保持；**新出现的能力重新询问**（试验分支已经是这个行为，保留）。

## 5. 命名

- 内置样例与官方插件：`cpl-` 前缀（issue 指定）。
- 第三方：`^[a-z0-9]([a-z0-9.-]{1,62})[a-z0-9]$`，允许点号（试验分支的 `ds.hu.*` 写法不用改）。
- 发布给模型的工具名仍是 `plg__<id 扁平化>__<tool>`，总长 ≤64。
  **已核**：当前树里没有任何内建工具用 `plg__` 前缀（`BuiltInToolNames.all` 由
  `search/web_fetch/read_chat_context/memory/local/workspace` 拼成），所以前缀本身保证不与内建冲突；
  插件之间靠安装时算一次发布名、重复即拒（扁平化会把 `a-b` 与 `a_b` 撞成同一个）。

## 6. 要你定的一件事

这套「清单声明 + 安装时授权 + 工具走既有审批 + 升级重问」可不可以直接落？
特别确认三点：

- 新增 6 个能力（`chat.read/chat.write/events/notify/secrets/theme`）的范围是否合适；
- 动作表放在 `contributes.slots[].actions` 里静态声明（菜单不需要叫醒插件）；
- `cpl-` 只保留给内置/官方，第三方用点号命名。
