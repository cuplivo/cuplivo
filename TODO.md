# TODO

## 运行时转向 WebView + JS

- [x] 备份 Lua 现状并把运行时代码下线（留档：`backup/plugins-lua-03056757f`）
- [x] 清单只接受 `runtime: "js"`，入口必须是 `.js`
- [x] 桥的线上格式 + shim + 6 条无浏览器往返测试
- [x] `cpl-hello` 移植到 JS（内置样例仍有真实资产可测）
- [x] 桥接协议：`{kind,id,op,payload}` / `{kind:'rendered'}`，一次调用一次往返（批处理留待需要时）
- [ ] 清单改成 `runtime: "js"` + 入口与资源加载方式
- [x] 一插件一 WebView：一份文档两用（槽位不可见 / 面板显示），无重载、无二次求值
- [x] 运行时池：照抄浏览器（桌面 6 / 移动 3、淘汰未钉住的最旧、静置 30 分钟释放），7 条测试
- [x] 能力门控接到 JS 桥（同一套 `PluginCapabilityGate`，已测：授予的落盘、未授予的拒绝）
- [x] 真实 WebView 宿主：`PluginWebClient` + `PluginWebHost`，Lua 宿主与 wasm 运行时已删除
- [ ] 设备上跑一次：`cpl-hello` 真的出现在页脚（本环境无引擎，只能到真机验证）
- [ ] `PluginCreator` 在 web 运行时上重做（随内核一起删除，`plugin_check`/`plugin_try` 暂时没有实现）
- [ ] GenUI 不变，改由 JS 生成同一棵树
- [ ] 两个已发布样例按 JS 重写：`cpl-token-ratio`、`cpl-new-words`
- [ ] 性能复测：同一张表，用 JS 重跑，与 Lua 的数字并列记录
- [ ] Linux：插件入口在这些平台上关闭并说明

## 保留不动

- [x] 清单、能力（17 个）、GenUI、槽位、存储、模型角色与绑定
- [x] 同步：kind/family/`plugin-dir` blob/两引擎测试/删除语义
- [x] 安装记录与更新（`.install.json`、`.trash`、data 保留）
- [x] 账本分片、guest 内存看门狗（Lua 侧，随备份一起封存）

## 已知取舍

- 失控脚本**不可中断**：只能销毁整个 WebView 再重建。卸载/重建的代价要进测试。
- 沙箱从"默认禁止"变成"默认允许、逐条禁止"：CSP、不透明源、消息桥三条都要对。
