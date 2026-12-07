# TODO — `feat/plugin` 距离可合并

## 重放（2026-12-07）

分支从 `e0832d2b4` 起共 81 个提交，但前 27 个是 Cuplivo 自己的线（v1.3.7 落地 + 5.0.1）——
master 已经在 v1.3.8 上重做过。真正属于插件的是第 27–80 个，**54 个**。

重放做成了一次三方合并：合并基取插件前的那一点 `6e5f32045`，所以"我们的改动"只是插件本身，
master 的 v1.3.8 重做、群聊、subagent、创作卡片、侧栏重构都活着。结果是一个提交
`a24922906`（216 个文件，+23 373/−336）；54 个提交的标题记在提交正文里，原件在
`backup/plugin-1a2a0eeb5`。

按 master 的新形状改的四处：

- `DesktopSettingsNavigationTarget` 枚举 → 带 `pane` 的 record：插件是 `DesktopSettingsPane.plugins`
- `AppTool` 在 v1.3.8 被删掉、换成可定制侧栏条目：抽屉里的工具菜单项没有宿主了
- `_ModelCard` / `_TactileRow` 抽到 `shared/widgets/model_card.dart`：对 master 的新页面也做同样的抽取
- 抽屉拆成桌面列 + 移动布局：footer 槽位分别接在桌面列底栏之前与移动端 `footer`

重放后被发现并修掉的三处行为偏差：

- 桌面侧栏的插件按钮落进了底部 chrome 组（主题/设置）——回到条目列末尾
- 设置里的插件图标仍是 `Box`——桌面菜单与移动设置行都改成 `Puzzle`
- 桌面点开插件会铺满整个窗口——收窄到设置面板的内容区（`panelFrame`，见 `u-panel-surface.md`）

## 闸门状态（每次改动后重跑）

| 闸门 | 命令 | 状态 |
|---|---|---|
| 静态分析 | `dart analyze --fatal-infos lib test integration_test tool` | ✅ 干净 |
| 插件测试 | `flutter test test/core/services/plugins test/features/plugins` | ✅ 153 通过（含面板裁剪的新用例） |
| 邻近目录 | `flutter test test/features/settings test/features/home test/features/scheduled_tasks` | ✅ 与插件目录合跑 2 231 通过 / 1 跳过 |
| 全量测试 | `flutter test` | ✅ 15 729 通过 / 107 跳过 / 0 失败（修复后重跑；重放那一轮的 1 条失败是懒列表挤掉菜单项，已修） |
| 本地化 | `python tool/l10n/translate.py check` | ✅ 4 个语言各 0 pending / 6 420 条 |
| 格式 | `dart format --output=none --set-exit-if-changed`（改动文件） | ✅ 干净（Dart 3.13.0，与 CI 同版本） |
| 集成·渲染 | `… plugin_web_render_test.dart -d emulator-5554` | 重放前 ✅ 2756 ms / 31 ms；Windows 592 ms / 5 ms。**重放后未重跑** |
| 集成·沙箱 | `… plugin_web_sandbox_test.dart -d …` | 重放前 ✅ 两类违规全被拦。**重放后未重跑** |
| 集成·面板 | `… plugin_web_panel_test.dart -d …` | 重放前 ✅ `loads=1` 前后不变。**重放后未重跑** |
| 手工设备验证 | Windows release 构建 | 重放前 ✅ 页脚两行。**重放后未重验** |

> Windows 的 `flutter test -d windows` 在本机**间歇性**报
> `Error waiting for a debug connection`（发生在 Dart 代码之前，与插件无关）；
> 同一批测试在 Android 上稳定通过。记录在这里，不当成通过。

## 重放后的待办

- [ ] **设备/桌面重验**：抽屉 footer 位置、导航栏插件按钮、桌面面板裁剪、设置图标。
      集成测试在重放前是绿的，但重放改了宿主与抽屉的结构，需要在新基线上重跑
- [ ] **评审 #3 的报告文案**（下面仍未做的那条）
- [ ] **移动端的插件快捷入口**：v1.3.8 删掉工具菜单后只剩设置页那一行；正确的补法是把
      插件做成 `SidebarEntry`（枚举 + 标签 + 默认可见性 + 桌面路由），不是再挂一个按钮
- [ ] **面板在真桌面的观感**：AppBar 与插件的边界、插件自己的滚动区，还没有人看过
- [ ] release 性能数字与 iOS / macOS（沿用下节）

## 重放前已经做完的

- [x] 全量 `flutter test`（v1.3.7 线上）：安静机器上 15 128 通过、3 条 sync 时序 flake
      （单独重跑全过）。重放后的数字见上面的闸门表
- [x] **Android 上跑一次**：模拟器 API 36，渲染 / 沙箱 / 面板三个集成测试都通过；
      界面上也走通了——插件列表、授权卡、页脚 `Hello from a plugin · drawn 1 times`
- [x] **沙箱的拦截侧**：故意违规的插件证明 `fetch`、`WebSocket`、`file://`、
      导航、未授权的内联脚本全部被拦，且 `data:` 图片照常加载（对照组）
- [x] **面板**：同一份页面换位置，`loads=1` 前后不变
- [x] `CONTEXT.md` 的 Plugins 一节改成 WebView + JS 的事实
- [x] `docs/design/plugin-system/README.md` 标出旧文档描述的是 Lua

## 评审发现（全部关闭）

- [x] **插件目录同步：发起方永远赢**（评审 #1，Sev 7）——已按 U-Sync-2 修好：
      逐文件 LWW，钟是文件自己的 mtime（复用 `sync_merge` 的 `peerWorkspaceFileWins`；
      同一毫秒按内容哈希定，两端结论相同）；被替换的文件进 `<plugin>/.superseded/`，
      不进哈希、不再同步、不被清理。守卫已验证会红。
      时钟由包内的 `.sync-stamps.json` 携带——zip 的 DOS 日期字段跨时区会差 8 小时，
      用它会让"对端永远更旧"。
- [x] **被同步挤掉的插件目录被当成"技能正文"暂存**（评审 #3，Sev 6）——已修：
      插件平面自己把被替换的目录**复制**到 `<plugins>/.trash/<id>-<stamp>/`
      （复制不是移动，因为活目录是合并的基底），不再走 `stageSkillBody`。
      测试断言 `.trash` 里留着旧版 `plugin.json`。
- [x] **`plugin_model_v1` 是一个没人读写的 synced 键**（评审 #5，Sev 3）——已删：
      键、`SettingsProvider` 的字段与读写、注册表里那一行、以及 pin 测试里的期望。
      设备本地的 `PluginModelBindings` 现在是唯一的权威。

## 第二轮评审（`baf8beac9..HEAD`）

- [x] **#1 stamp 清单绕过解压上限**（Sev 7）：`.sync-stamps.json` 在自己的 1 MB 上限之后
      才解压，同样的载荷换个名字会被拒、换这个名字就吃掉几百 MB。已修 + 测试。
- [x] **#2 `.trash/` 每会话整包复制、无人清理**（Sev 4）：改成**按文件**留
      `<plugin>/.superseded/<stamp>/`，只在真的替换时创建；最多保留 8 次；
      不再复制 `data/`。
- [x] **#4 收敛测试的守卫是恒真式**（Sev 3）：两条 export 必然相等。改成断言
      两台设备的 `hashOf` 相等（它们持有不同的 stash），并断言归档里没有
      `.superseded/` 与 `.install.json`。
- [x] **#5 `applyZip` 的参数注释说的是反的**（Sev 2）：已改。
- [x] 评审附带的四条：`.install.json` 不再上传（它是本机基线）；插件更新不再删掉
      `.superseded/`；删掉生产里已无调用方的 `preserveBody` 接缝；`kSyncProtocolVersion`
      12 → 13（zip 形状变了）。
- [ ] **#3 "n 个文件被替换" 的报告文案还没做**（Sev 4）。代码只返回 union 合并过的路径，
      替换是静默的。要做需要新增一个 ARB 键并重生成 7 个语言 + `translate.py` 指纹，
      接在 `sync_messages.dart:344` / `sync_report_breakdown.dart:213` 这两处。
      下一轮做，不混在这次的同步修复里。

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
