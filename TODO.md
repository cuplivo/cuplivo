# TODO — `feat/plugin` 距离可合并

## 闸门状态（每次改动后重跑）

| 闸门 | 命令 | 状态 |
|---|---|---|
| 静态分析 | `dart analyze --fatal-infos lib test integration_test tool` | ✅ 干净 |
| 插件测试 | `flutter test test/core/services/plugins test/features/plugins` | ✅ 147 通过 |
| 集成测试（真引擎） | `flutter test integration_test/plugin_web_render_test.dart -d windows` | ✅ 通过，first 592 ms / steady 5 ms |
| 全量测试 | `flutter test` | ✅ **15,131 通过 / 95 跳过 / 0 失败**（16 分钟） |
| 本地化 | `python tool/l10n/translate.py check` | ✅ 0 pending |
| 格式 | `dart format --output=none --set-exit-if-changed`（改动文件） | ✅ 干净 |
| 设备验证 | 手工 | ✅ 页脚两行（Windows） |

## 合并前必须做

- [x] **全量 `flutter test` 绿**：15,131 通过、0 失败；三条已知 flake 这次都没复现
      （`migration_app_test`、`mermaid_windows_bridge_test` 仍是 flake，不是回归）
- [ ] **Android 上跑一次**——它是这个 app 的主要用户群，而 Android 的 WebView 是另一个引擎
- [ ] **沙箱的拦截侧**：写一个故意违规的插件，证明 CSP 拦住 `fetch`、导航被 CANCEL、
      `file://` 读不到邻居。现在只验过"该放行的放行了"
- [ ] **面板在真机验一次**：本轮把它从"再开一份 WebView"改成"同一份页面换位置"，
      脚本不重跑、状态还在，但没有任何真机证据
- [x] `CONTEXT.md` 的 Plugins 一节改成 WebView + JS 的事实（合并硬阻塞，已完成）
- [x] `docs/design/plugin-system/README.md` 标出 2026-12-01 之前的主文档描述的是 Lua

## 可以合并后补

- [ ] release 构建的性能数字（现在只有 debug 的 592–742 ms / 2–5 ms）
- [ ] iOS / macOS 各跑一次
- [ ] 多文件插件：现在入口内联、`allowFileAccess: false`，所以插件必须单文件
- [ ] `http` 能力：`connect-src` 已经按清单开口，但宿主侧的 `http` 转发操作还是 `_todo`
- [ ] `PluginCreator`（`plugin_check` / `plugin_try`）：查过备份分支，Lua 时代它也没有调用方，
      等有人要再做

## 已知不支持（要写进 release notes）

- **Linux 与 Web** 没有插件：没有内嵌 WebView。与浏览器共用同一条平台判定
- **一个插件一份文档**：不能有多个页面，也不能在面板里加载外部脚本
- **失控脚本不可中断**：只能销毁整个 WebView 再重建，页面状态一起丢
- **沙箱不是同源隔离**：`loadData` 出来的文档没有自己的源，隔离来自能力门控 + CSP

## 这一路的关键证据（都在仓库里）

- 为什么换：`docs/design/plugin-system/rounds/u-runtime-webview.md`
- 每条已定决策：`docs/design/plugin-system/rounds/decisions.md`
- 真机第一次跑通：`docs/design/plugin-system/rounds/device-run-2026-12-01.md`
- 性能并列表：`docs/design/plugin-system/rounds/perf-webview-2026-12-01.md`
- Lua 存档：分支 `backup/plugins-lua-03056757f`（已推送，不再维护）
