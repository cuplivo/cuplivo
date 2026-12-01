# TODO

## 运行时转向 WebView + JS

- [x] Lua 下线并留档（`backup/plugins-lua-03056757f`）：解释器、wasm、宿主、创建器
- [x] 清单只接受 `runtime: "js"`，入口必须是 `.js`
- [x] 桥：一次调用一次往返（`callHandler` 直接返回），生成了 `rendered` 才回消息
- [x] 一插件一 WebView：一份文档两用，槽位不可见、面板显示，不重载不二次求值
- [x] 运行时池照抄浏览器（桌面 6 / 移动 3、淘汰未钉住的最旧、静置 30 分钟）
- [x] 能力门控接在同一条 `PluginCapabilityGate` 上（授予的落盘、未授予的拒绝）
- [x] 真实宿主：`PluginWebClient` + `PluginWebHost`，挂在应用外壳上
- [x] Linux/Web 关闭插件入口，与浏览器共用同一判定
- [x] 两个样例按 JS 重写，内置样例测试钉住 index/文件/槽位/只求值一次
- [x] 沙箱：CSP 随文档走（`connect-src` 来自 `http.allow`，脚本按哈希放行）、
      入口内联、`allowFileAccess` 与导航全关、8 条 CSP 测试

## 还没做

- [x] 设备上跑一次：Windows 上页脚两行都出来了
      （`docs/design/plugin-system/rounds/device-run-2026-12-01.md`）
- [x] 性能复测：首次 592–742 ms（Lua 24–29 s）、稳态中位 2–5 ms（Lua 1.99 s）
      ——见 `docs/design/plugin-system/rounds/perf-webview-2026-12-01.md`
- [x] 集成测试跑通：真引擎 + 真桥 + 真往返，`flutter test … -d windows` 绿
- [ ] 沙箱真的挡住了什么：CSP 拦 `fetch`、导航被 CANCEL、`file://` 读不到
      邻居——要一个故意违规的插件来验，不能因为“该放行的放行了”就算过
- [ ] Android / iOS / macOS 各跑一次（目前只验过 Windows）
- [ ] 面板（同一份页面换位置）在这台机器上验一次，用户上次构建里不含它

## 保留不动

- [x] 清单、17 个能力、GenUI、槽位、存储、模型角色与绑定
- [x] 同步：kind/family/`plugin-dir` blob/两引擎测试/删除语义
- [x] 安装记录与更新（`.install.json`、`.trash`、data 保留）

## 不做

- `PluginCreator`：查过备份分支，它在 Lua 时代也**没有任何调用方**——`plugin_check` /
  `plugin_try` 从没注册到任何工具面。重建它等于造一个没人用的东西，等有人要再说。

## 已知取舍

- 失控脚本**不可中断**：只能销毁整个 WebView 再重建（没有 isolate 可杀）
- 沙箱不靠同源策略：文档没有自己的源，隔离来自硬件级的两样——能力门控与 CSP
