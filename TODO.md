# TODO — `feat/plugin` 距离可合并

## 闸门状态（每次改动后重跑）

| 闸门 | 命令 | 状态 |
|---|---|---|
| 静态分析 | `dart analyze --fatal-infos lib test integration_test tool` | ✅ 干净 |
| 插件测试 | `flutter test test/core/services/plugins test/features/plugins` | ✅ 147 通过 |
| 全量测试 | `flutter test` | ✅ 15,128 通过 / 95 跳过 / 3 失败——三条都是 `sync` 的时序测试（`/sync/ping` ×2、前提重读 ×1），**单独重跑 199 条全过**，判定为全量并发下的 flake |
| 本地化 | `python tool/l10n/translate.py check` | ✅ 0 pending |
| 格式 | `dart format --output=none --set-exit-if-changed`（改动文件） | ✅ 干净 |
| 集成·渲染 | `flutter test integration_test/plugin_web_render_test.dart -d emulator-5554` | ✅ Android 首次 2756 ms / 稳态 31 ms；Windows 592 ms / 5 ms |
| 集成·沙箱 | `… plugin_web_sandbox_test.dart -d …` | ✅ 两类违规全被拦，Windows + Android |
| 集成·面板 | `… plugin_web_panel_test.dart -d …` | ✅ `loads=1` 前后不变（不重载） |
| 手工设备验证 | Windows release 构建 | ✅ 页脚两行 |

> Windows 的 `flutter test -d windows` 在本机**间歇性**报
> `Error waiting for a debug connection`（发生在 Dart 代码之前，与插件无关）；
> 同一批测试在 Android 上稳定通过。记录在这里，不当成通过。

## 合并前必须做

- [x] 全量 `flutter test`：安静机器上 15,128 通过、3 条 sync 时序 flake（单独重跑全过）
- [x] **Android 上跑一次**：模拟器 API 36，渲染 / 沙箱 / 面板三个集成测试都通过；
      界面上也走通了——插件列表、授权卡、页脚 `Hello from a plugin · drawn 1 times`
- [x] **沙箱的拦截侧**：故意违规的插件证明 `fetch`、`WebSocket`、`file://`、
      导航、未授权的内联脚本全部被拦，且 `data:` 图片照常加载（对照组）
- [x] **面板**：同一份页面换位置，`loads=1` 前后不变
- [x] `CONTEXT.md` 的 Plugins 一节改成 WebView + JS 的事实
- [x] `docs/design/plugin-system/README.md` 标出旧文档描述的是 Lua

## 评审发现、尚未处理（合并前要定）

- [ ] **插件目录同步：发起方永远赢**（评审 #1，Sev 7）。`sync_data_plane.dart:1057`
      给 `applyZip` 传的是字面量 `remoteIsNewer: true`，于是响应方的非 union 文件
      必被覆盖，而响应方在推送后才广播自己的哈希，发起方也就永远拉不到对方的版本。
      设计文档要的是**逐文件 LWW**，但它需要的时钟从来不存在。三种改法：
      (a) 由目录行的 `updatedAt` 判定整包方向；(b) 给每个文件一个时钟；
      (c) 冲突时两边都留（`.conflict` 副本），让人来选。我倾向 (a)+保留副本。
- [ ] **被同步挤掉的插件目录被当成"技能正文"暂存**（评审 #3，Sev 6）。
      `sync_provider.dart:665-677` 调 `stageSkillBody`，还原时写进**技能**根目录，
      随后被 rescan 收成一个新技能。`plugin_catalog.dart:378-383` 的注释已经说过
      插件目录不是回收站的已知类型——本地更新路径因此用自己的 `.trash/`，
      同步路径却反过来。要么给回收站加一个 `pluginDir` 类型，要么这条路径也走 `.trash/`。
- [ ] **`plugin_model_v1` 是一个没人读写的 synced 键**（评审 #5，Sev 3）。
      真正的决定在设备本地文件里（`plugin_model_bindings.dart`）。按"一个决定一个
      权威"的规矩，应该把这个键连同 `SettingsProvider` 的字段一起删掉。

## 可以合并后补

- [ ] release 构建的性能数字（现在只有 debug：592–742 ms / 2–5 ms；Android 模拟器 2756 ms / 31 ms）
- [ ] iOS / macOS 各跑一次
- [ ] 多文件插件：入口内联 + `allowFileAccess: false`，所以插件必须单文件
- [ ] `http` 能力：`connect-src` 已按清单开口，宿主侧 `http` 转发操作仍是 `_todo`
- [ ] `PluginCreator`（`plugin_check` / `plugin_try`）：Lua 时代也没有调用方

## 已知不支持（要写进 release notes）

- **Linux 与 Web** 没有插件：没有内嵌 WebView，与浏览器共用同一条平台判定
- **一个插件一份文档**：不能多页，面板也不加载外部脚本
- **失控脚本不可中断**：只能销毁整个 WebView 再重建，页面状态一起丢
- **沙箱不是同源隔离**：`loadData` 的文档没有自己的源，隔离来自能力门控 + CSP

## 这一路的关键证据（都在仓库里）

- 为什么换：`docs/design/plugin-system/rounds/u-runtime-webview.md`
- 每条已定决策：`docs/design/plugin-system/rounds/decisions.md`
- 真机跑通（Windows + Android）：`docs/design/plugin-system/rounds/device-run-2026-12-01.md`
- 性能并列表：`docs/design/plugin-system/rounds/perf-webview-2026-12-01.md`
- Lua 存档：分支 `backup/plugins-lua-03056757f`（已推送，不再维护）
