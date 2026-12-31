# 槽位就绪度：哪个槽位解锁哪些样例

> **本文件是出处，不是活清单。** 排期与状态在 [`../todo.md`](../todo.md)。

> 只读调研（2026-12-09）。三个只读子代理分别看「动作类槽位」「页面类槽位」「能力与主题」，
> 结论在此汇总。`file:line` 都是本分支 `feat/plugin` 的实际位置。
> 判断标准只有两条：**宿主今天有没有真在渲染这个槽位**，以及**补上它要动多少地方**。

## 一、槽位侧：11 个槽位里，宿主真的挂着的有几个

| 槽位 | 挂载点 | 现状 | 缺口 | 代价 |
| --- | --- | --- | --- | --- |
| `sidebar.footer` / `composer.header` / `composer.footer` | 侧栏底部（`SideDrawer` 自己的底部列，不计入 `inputBarHeight`）；输入框上/下（`ChatInputSection` / `ChatInputBar`，同在 `inputBarKey` 测量子树） | **已挂**（#1187 方案 A） | 无 | — |
| `panel.page` | `plugin_web_host.dart:203`/`:353`、`plugins_settings_pane.dart:49`、`plugin_provider.dart:169` | **已挂**（桌面收进设置面板、移动铺满） | 移动端顶部没有标题栏（见审计第 1 条） | 小 |
| `selection.actions` | `chat_message_widget.dart:3097` → `app_selection_area.dart:797` → `selection_quick_toolbar.dart:78`；数据 `plugin_provider.dart:264` | **已挂，但只有一处** | 全仓 20 个选择区构造点只有 1 个传了插件动作；粒度是「一个插件一项」 | 小 |
| `composer.actions` | 无；锚点是 `chat_input_bar.dart:3375`/`:3389`，`_OverflowAction` 形状 `:5514`，渲染点 `:5220` | 无 | 列表末尾加一条，宽度与溢出由 `LayoutBuilder` 自动吸收 | 小 |
| `chat.message.actions` | 无；锚点 `message_more_sheet.dart:106` | 无 | 返回值是闭枚举 `MessageMoreAction`（`:31`），插件动作表达不了；同一文件里桌面 `:146` 与移动 `:477` 两份字面量，另有右键菜单第三份（`chat_message_widget.dart:2399`） | 中，风险高 |
| `workspace` | 无；名字只在 `plugin_manifest.dart:112` | 无 | 缺一个入口与一种「工作区形态」；若按契约由 slot 现算网页，还缺形状分发 | 小（入口）/ 中（契约） |
| `chat.webview` | 无；名字只在 `plugin_manifest.dart:113` | 无 | 消息流没有插件插入点，也**没有「哪条消息挂哪份页面」的归属模型**；UI 侧还标着「待画」 | 大 |
| `settings.section` | 无 | 无 | 一个设置页要 4–6 处登记 | 中 |
| `theme.tokens` | 无；`manifest.themeTokens` 无消费者 | 无 | 只差把 token 接到主题；见下 | 中 |

两条**结构性前提**，比单个槽位更值得先决定：

1. **形状分发**：`plugin_slot_view.dart:114-124` 无条件给插件返回值加 `ui … catalog` 头并当 GenUI 画。
   `plugin_renderer.dart:6` 只回一个 `String`，不带形状。任何「网页形状」的槽位今天都会被当 GenUI 解析然后失败。
2. **动作元数据**：`PluginSummary` 只暴露槽位名字符串（`plugin_summary.dart:71,94`），
   manifest 里解析好的 `PluginActionSpec {id, titles, icon}`（`plugin_manifest.dart:138-149`）没有任何 UI 消费者。
   所以今天的动作槽位**每个插件只能出一样东西**，做不出「生词本 → 查词 / 朗读 / 收藏」。

## 二、样例侧：要装一个样例，缺什么

| 样例 | 要的槽位 / 能力 | 宿主现状 | 缺口 | 代价 |
| --- | --- | --- | --- | --- |
| `cpl-new-words` | `selection.actions`、`panel.page`、`llm` | 槽位已挂；`llm` 已实现并且这个样例已经在调（`main.js:134`） | 动作粒度（见上）；选择区覆盖只有 1/20 | 小 |
| `cpl-abyss` | `theme.tokens` | 网关里是 `_todo`（`plugin_capability_gate.dart:190`）；主题在 `main.dart:1431-1622` 是一串嵌套闭包，没有插入点 | 走「只改气泡」可零架构接入（`ChatBubbleStyleOverrides` 12 个字段）；改全局必须拆闭包 | 小（气泡）/ 中（全局） |
| `cpl-mini-phone` | `workspace`、`storage` | 整窗隔离 WebView 已跑通（就是今天的面板） | 只差一个入口与「工作区」这个名字 | 小 |
| `cpl-personal-track` | `panel.page`、`notify`、`events` | 面板已挂；通知底座已有（`notification_service.dart:171/211`，但绑在会话上）；事件只有宿主内部广播 | `notify` 要一个通用 `show(pluginId,…)` + 独立渠道；`events` 要桥上的推送通道（今天只有 call/rendered 两种消息） | 小 + 中 |
| `cpl-chinese-checkers` | `chat.webview` | 无 | 归属模型 + 消息流锚点 + 形状分发 | 大 |
| `cpl-qqbot` | `chat.write`、`events`、`secrets`、`composer.actions` | 三条能力都是 `_todo`；`secrets` 单独做完也没用（要 `http` 代注入，`http` 也是 `_todo`） | 发送钩子（`home_page_controller.dart:1852`）、追加（`chat_service.dart:3951`）、逐次审批 UI | 大 |
| `cpl-pyrun` | `workspace`、`tools` | 同 mini-phone | 同 mini-phone | 小 |

## 三、建议顺序

1. **`workspace` 入口形态**——一次解锁 3 个样例（mini-phone、pyrun、personal-track 的前半），
   复用已经跑通的整窗隔离 WebView，不碰 schema。
2. **动作元数据 + 选择区补全**——把 `PluginActionSpec` 透到 `PluginSummary`，顺带把 20 个选择区
   里没接的 19 个接上；让 `cpl-new-words` 真正像个插件。
3. **`theme.tokens` 先只做气泡**——`cpl-abyss` 当天可用，不动 `main.dart` 的主题闭包。
4. **`composer.actions`**——为 `cpl-qqbot` 铺路，本身很小。
5. **`events` 推送 + `notify` 通用入口**——`cpl-personal-track` 的后半。
6. **`chat.write`**——`cpl-qqbot` 的正体，要动发送与落库两条核心路径。
7. **`chat.webview`**——先定「哪条消息挂哪份页面」的归属模型，再谈渲染。

**总纲：只能做一条，就做 `workspace` 的入口形态。** 它最便宜、不碰数据库、复用已有的整窗 WebView，
而且一次让三个样例从「做出来没地方放」变成「能装、能点、能看」。

## 四、调研顺带发现的两处小洞

- **`llm` 能力在同意卡上显示成英文单词 `llm`**：`plugin_capability_labels.dart:9-26` 的 switch 覆盖了 17 个能力里的 16 个，
  漏了 `llm`，ARB 里也没有 `pluginCapLlm`。这是唯一一个「插件会花用户 token」的能力，恰恰没有说明。
  修它要动 7 份 ARB 加 `tool/l10n` 的指纹状态，属于一次独立的 l10n 提交。
- **没有一条槽位需要动数据库**：插件状态全在 `<appData>/plugins/<id>/`（清单 + 目录哈希 + `data/`），
  库里只有 `extension_entity_rows` 的一行 JSON（`plugin_provider.dart` 的 `_publishRow`）。
  11 个槽位、7 个样例，没有一条需要新表或新列。
