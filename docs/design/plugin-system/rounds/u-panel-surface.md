# 面板：把已经存在的那份页面显示出来

## 现在是什么样

`plugin_panel_page.dart` 还是 Lua 时代的写法：自己开一个 WebView、`loadHtmlString`
加载 `ui/index.html`、再把账本 JSON 塞进 `window.__CUPLIVO_LEDGER__`。
它和运行槽位的那份页面**是两个东西**：没有 shim，没有桥，所以页面上任何
`cuplivo.store` 都是 `cuplivo is not defined`（截图已确认）。

## 已经定过的方向

U-WebView-Instances 里定的是：**一插件一份文档**，槽位时不可见、面板时显示，
不重载、不二次求值。所以面板不是"再开一个 WebView"，而是"把那一份变可见"。

## 两种做法

### A｜面板是宿主里的一个全屏位置（推荐）

`PluginWebHost` 已经在应用之上管着所有页面。给它加一个状态：`_panelId`。

- 没有面板：页面停在 1 px（现状）。
- 打开面板：同一份页面改成 `Positioned.fill`，铺满窗口；返回按钮是 `Stack` 里
  压在它上面的 Flutter 组件。
- 关闭：回到 1 px。**文档不变，脚本不重跑**，页面里的状态（滚动位置、输入框）
  都还在——这正好是"一插件一份文档"想要的效果。

代价：面板不是一条 `Navigator` 路由，而是一个覆盖层。所以
`Navigator.push(PluginPanelPage(...))` 的那些调用点要改成
`PluginWebHostState.instance?.openPanel(id)`；`PluginPanelPage` 这个路由页可以删掉。
Esc / 返回键要自己处理（一条 `PopScope`）。

### B｜面板自己再开一份 WebView（现状的修法）

把 `plugin_panel_page.dart` 改成用同一套 shim + CSP，但仍然独立加载一次文档。

- 改动小，路由语义天然（返回键、手势、`Navigator` 都不用管）。
- 代价：**一个插件两份文档**。`$state` 在面板里改的东西，页脚那份不知道；
  两份都要占内存；`cuplivo.store` 的写入顺序变成两个上下文竞争。
  这恰好违反了已经定过的 A1。

## 我的建议

**A。** 理由不是省资源，是**一致性**：面板和页脚必须看到同一份状态，否则用户
在面板里点了"复习完了"，页脚还显示"今天要复习 3 个"，而且没人能解释为什么。

## 需要你拍的

面板改成覆盖层（A），还是保留独立路由、再开一份文档（B）。

## 顺带要做完的

- 面板要显示插件自己的 `ui/index.html`，没有页面的插件显示一行"这个插件没有面板"。
- 打开面板时通知运行时：`setPanelOpen(id, true)` —— 池子已经支持，这就是"钉住"。
- 面板里的 `cuplivo.ui('open_panel')` 反过来要能关自己。
- 删除 `plugin_panel_page.dart` 里那套 `__CUPLIVO_LEDGER__` 注入和它自己的 CSP。

## 落地后的修订（2026-12-07，重放到 v1.3.8）

A 的机制不变——**还是同一份页面，还是宿主管着它**——但"大盒子"在桌面上不再等于
整窗：设置面板里点开插件时，页面被限制在设置面板的内容区里，像管理页一样。

做法是给宿主加一个 `panelFrame`：面板页（`PluginPanelPage`）先量出自己的 body 矩形，
再打开面板；宿主把同一个 WebView 摆进那个矩形。页面**没有**被搬进面板的子树——
`InAppWebView` 换父节点就会被重建，重建就是重载，状态全丢，那正是 A 要避免的事。
矩形在每次 build 时重报，所以拖侧栏、改窗口大小都跟得上；面板页被销毁（例如切到
另一个设置面板）时释放矩形并解除 pin，否则下一个插件会开在上一个的框里。

移动端不变：没有面板页报矩形，`panelFrame` 为 null，面板照旧铺满窗口。
全屏时的浮动返回键也只在没有矩形时出现——有矩形时返回在面板页自己的 AppBar 上。

## 被 U-WebView-Host A 取代（2026-12-20）

覆盖层 + `panelFrame` 的方案已删除。现在 WebView 挂在面板页自己的子树里（`PluginPageView`），
引擎从 headless 起步、首次显示转换一次，之后只切可见性或 keepAlive 重挂；不再有 1×1 页面、
App 级 Stack 和「量洞报矩形」。详见 `rounds/u-webview-host-a.html` 与 `decisions.md`
的 U-WebView-Host 条。本文的 A 方案描述保留为历史。
