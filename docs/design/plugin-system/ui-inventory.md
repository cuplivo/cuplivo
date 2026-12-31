# UI 清单：所有用户可见的部分

> 用户的要求：**UI 轮必须覆盖所有用户可见部分**。这份表是全集，每一行都要有一张图、
> 并且至少经过一轮过目。图都在 `rounds/u*.html`，用浏览器打开即可。

| # | 界面 | 什么时候出现 | 图 | 状态 |
| --- | --- | --- | --- | --- |
| 1 | 插件列表（设置→插件） | 日常入口 | `u1-a-compact-list.html` / `u1-b-cards.html` | ✅ 两版已画，待选 |
| 2 | 插件详情页 | 点进某个插件 | `u5-detail-uninstall-errors.html` | ✅ 已画（U5） |
| 3 | 安装 / 授权卡 | 安装第三方插件、升级新增能力 | `u2-install-consent.html` | ✅ 已画，待过目 |
| 4 | 卸载确认（含数据处置） | 卸载插件 | `u5-detail-uninstall-errors.html` | ✅ 已画（U5） |
| 5 | 插件出错的三种样子（清单非法 / 崩溃 / 超时） | 打开或刷新时 | `u5-detail-uninstall-errors.html` | ✅ 已画（U5） |
| 6 | 会话槽位（`sidebar.footer` / `composer.header` / `composer.footer`） | 侧栏底部、输入框上/下 | `u3-a-footer-above.html` / `u3-b-footer-below.html` | ✅ #1187 方案 A：三处都挂 |
| 7 | 面板页（`panel.page`，GenUI） | 从列表或动作进入 | `u4-panel-webview.html` | ✅ 已画，待过目 |
| 8 | 工作区（`workspace`，隔离 WebView） | 小手机、看板 | `u4-panel-webview.html` | ✅ 已画，待过目 |
| 9 | 消息动作条里的插件动作（`chat.message.actions`） | 长按消息 / 更多 | — | ❌ 待画（U6） |
| 10 | 划词菜单里的插件动作（`selection.actions`） | 选中文字 | — | ❌ 待画（U6） |
| 11 | 输入框左侧的插件动作（`composer.actions`） | 聊天输入区 | — | ❌ 待画（U6，v1 只有空态） |
| 12 | 聊天内嵌 WebView（`chat.webview`，跳棋） | 插件在消息里开一局 | — | ❌ 待画（U6） |
| 13 | 设置区槽位（`settings.section`，abyss 的主题选项） | 设置→外观 | — | ❌ 待画（U7） |
| 14 | 同步里的"仅本机"与插件同步状态 | 设置→同步 | — | ❌ 待画（U7） |
| 15 | 插件创造套件：入口、草稿卡、试运行、失败后修 | 设置→插件、聊天 | `u-creator-kit.html` | ✅ 已画（U-Creator，待过目） |
| 16 | 侧栏槽位（`sidebar.header` / `sidebar.footer`） | 桌面侧栏 / 主侧栏底部 | — | `sidebar.footer` 已挂；`sidebar.header` 仍不进 v1 |

## 分轮

- **U1**（待选）：列表样式 —— 紧凑列表 vs 卡片分组。
- **U3**（已由 #1187 方案 A 落定）：不再二选一；三处分别是侧栏底部、输入框上方、输入框下方。
- **U-Creator**（待过目）：创造套件的三屏（入口 / 草稿卡 / 试运行与失败重试）。
- **U5**（已画）：详情页、卸载确认、三种错误态。
- **U6**（待画）：消息动作条、划词菜单、输入框动作、聊天内嵌 WebView。
- **U7**（待画）：设置区槽位、同步"仅本机"、Creator Mode 开关。

U2 与 U4 只是过目，不占决策轮；它们会跟相邻的决策轮一起上屏。
