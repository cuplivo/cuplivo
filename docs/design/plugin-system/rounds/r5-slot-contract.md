# R5｜槽位契约：宿主认槽位，不认插件

> 前提：方向已定为 **B（统一到消息 GenUI）**。所以本页的"界面"一律指 **GenUI 源**，
> 插件作者写表、由随附的前置库转成源（R2b 二）。
> 本轮定：槽位名、返回形状、失效方式、宿主侧改造代价。不写实现。

## 1. 三种返回形状

| 形状 | 插件交回 | 宿主怎么用 | 用在哪些槽位 |
| --- | --- | --- | --- |
| `ui` | 一段 GenUI 源（首行 `ui 1 catalog "kelivo.native/1"`） | `UiStreamParser` → 校验 → `GenUiSurface` | 侧栏底部、输入框上方/下方、面板、设置区 |
| `actions` | `[{id, title, icon?}]`，最多 8 条 | 宿主画自己的菜单项/按钮，点击回插件 | 消息更多、选中文本、输入框工具条 |
| `web` | 一段 `kelivo-web` 文档（首行 JSON 元数据 + HTML） | 现有 `srcdoc` 沙箱 iframe（CSP `default-src 'none'`） | 会话内嵌面、独立 WebView 页 |

宿主按**首行**判定形状，不问插件。

## 2. 槽位表（v1 冻结这 11 个）

| 槽位 | 形状 | 今天的锚点 | 宿主侧代价 |
| --- | --- | --- | --- |
| `sidebar.footer` | ui | 主侧栏底部（右侧话题栏不重复挂） | 沿用 `PluginFooterSlot`；会话槽位要 `footer` 能力 |
| `composer.header` | ui | 输入框上方无锚点 | 插在 `ChatInputSection` 的 `Column`、`ChatInputBar` 之前，并入 `inputBarHeight` 测量 |
| `composer.footer` | ui | 输入框下方无锚点 | `ChatInputBar` 的可选 footer，画在其 `SafeArea` 内 `Column` 末尾 |
| `chat.message.actions` | actions | 消息「更多」两套字面量（桌面 sheet / 移动 sheet）+ 封闭枚举 | 引入 `MessageActionSpec` 列表、删枚举；四处联动 |
| `selection.actions` | actions | `AppSelectionArea` 一个方法、四份平台按钮表 | `SelectionSession` 加 `actions`；一处改、17 个可选面受益 |
| `composer.actions` | actions | `_buildResponsiveLeftActions` 的 `_OverflowAction` 列表 | 追加到列表即可，溢出菜单免费 |
| `sidebar.header` / `sidebar.footer` | ui 或 actions | 侧栏 `Column` 字面量（桌面 rail + 移动 drawer 两处） | 新增 `SidebarEntrySpec` 列表；footer 是五个固定 45 px 按钮，ui 槽位要自己定高与滚动 |
| `settings.section` | ui | 一个设置页要 4–6 处登记 | 引入 `SettingsSectionSpec` 列表，移动端 + 桌面端各一棵树 |
| `panel.page` | ui 或 web | 试验分支已有独立面板页 | 桌面：`DesktopTab` + `_pageFor`；移动端无 tab 概念，走 `Navigator.push` |
| `workspace` | web | 试验分支已有隔离 WebView | 保留隔离参数，把写死的动作参数化 |
| `chat.webview` | web | `kelivo-web` fence 已有渲染路径 | 复用它，只换容器 |
| `theme.tokens` | 键值表 | 主题在一个闭包里拼装 | `themeDecorators` 列表，约 5 行 |

**关于 issue 第 5 条「主页设置旁边的按钮」**：主页 app bar 里**没有设置按钮**（已核），
设置入口在侧栏底部。所以那条实际落到 `sidebar.footer`；真正的 app bar 插槽
（两处字面量、成本低）先不开，等有插件真的需要。

**不开**：宿主任意 widget 树、任意路由、任意菜单项。

## 3. 每个槽位有高度预算（读代码算出来的，不是感觉）

GenUI 的组件不全是一个高度。量了一下（`AppSpacing.sm = 12`、`xxs = 4`、
`genui_theme.dart` 的字号表）：

| 组件 | 高度 | 形态 |
| --- | --- | --- |
| `Text` | ≈23 px | 行内 |
| `Badge` | ≈24 px | 行内胶囊 |
| `Progress`（待加） | ≈28 px（11 px 标签 + 6 px 条） | 行内 |
| `Metric` | **≈76 px** | **卡片**（内边距 12×2 + 标签 17 + 数值 31） |
| `Section` / `Callout` | ≥80 px | 卡片 |

所以：

- **`sidebar.footer` / `composer.header` / `composer.footer` 的预算 ≈44 px**：只能用行内组件
  （`Text` / `Badge` / `Progress` / `Divider` / `Markdown`）。
  插件在这里放 `Metric` 会立刻撑成 76 px，把消息区压掉两行。
- **`panel.page` / `settings.section` 用全套**：卡片、图表、表格、表单都在这里。
- 这条不是靠校验强制的（组件都合法），靠**文档 + 安装卡里的实时预览**。
  预览（见 U2）里那句"页脚现在长这样"就是让人一眼看到高度的唯一办法。

## 4. 不耦合的三条判据

1. `lib/` 里不出现任何插件名（测试夹具除外）。
2. 新增一个插件、新增一种该槽位的输出，**不需要改 `lib/`**。
3. 槽位渲染失败只影响该槽位；日志里有插件 id 与错误码。

**已知边界（诚实版）**：插件工具在消息时间线里只能拿到**通用卡片**——
`timeline_visibility.dart` 与 `workspace_tool_ui.dart` 是按工具名匹配图标的，
给每个插件工具写专用卡片就等于把插件名写进 `lib/`。通用卡片不够用时，
正确解法是让清单提供通用图标/标题字段，而不是在 Dart 里加 `if`。

## 5. 失效与交互：推，不轮询

- 宿主在"槽位该出现时"问一次；之后只有两种情况重问：
  插件自己 `cuplivo.ui.invalidate("sidebar.footer")`（或另外两个会话槽位），或宿主事件
  （切会话、生成完成）触发。切会话是**新 surface**（旧树隐藏、controller 替换、迟到响应丢弃）；
  同一会话的刷新保留 controller 与输入状态。`invalidate` 只标脏、同插件同槽位 ≥2 s 节流，
  且 slot 必须在 `manifest.contributes.slots` 中。详见 [`../chat-slots.md`](../chat-slots.md)。
- **没有定时轮询**：DSH 那类"每个槽位各自轮询宿主状态"的坑在结构上不存在。
- 点按钮 → GenUI 现有的 `Ask(text, context)` → 宿主转成 `action.invoke{slot, id, context, inputs}` 回插件。
- 输入控件：本地状态，值随下一次 `Ask` 一起交回（`read.inputs`）；
  "一拨就生效"的 `onChange` 是下一版的事（每次回调 ≈70 ms + 重渲染会丢焦点）。
- 同一个插件在不同槽位的输入状态互不串：surface owner 用 `plugin:<id>:<slot>`。

## 6. 宿主改造面（本轮最大的成本）

插件系统本身不大，**大的是把硬编码注入面改成注册表**：

| 改造 | 会碰到的既有代码 | 阶段 |
| --- | --- | --- |
| `SettingsSectionSpec` | 设置页两棵树 + 搜索索引 + 搜索跳转 | P1 |
| `sidebar.footer` / `composer.header` / `composer.footer` | 布局测量（后两者同一子树） | P1 |
| `LocalTool` 注册表 + 统一分发 | 500 行 `if` 链、权限门、两个工具开关 UI | P2 |
| `MessageActionSpec` | 消息按钮条、两套 sheet、枚举、24 个回调之一 | P2 |
| `SelectionActionSpec` | `AppSelectionArea` 四份按钮表 | P2 |
| `promptContributors` | 九条注入语句之间插一条 + 一个 `ContextSource` | P2 |
| `SidebarEntrySpec` | 侧栏两处 `Column` | P3 |
| `AppEvents`（4 个发射点） | 发送、切换、生成开始/结束 | P3 |
| `themeDecorators` | `main.dart` 主题闭包 | P4 |

每条都要求：**先写"现有行为逐格不变"的守卫测试，再改**。

## 7. 要你定的一件事

这 11 个槽位、三种返回形状、推送式失效，可不可以就这样冻结？
特别确认两点：

- `composer.header` 与 `composer.footer` 共用输入栏的测量子树（`sidebar.footer` 走侧栏自己的列）；
- v1 冻结 11 个，其余入口等有真实插件要再开口子。
