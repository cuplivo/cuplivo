# TODO

## 运行时转向 WebView + JS

- [ ] 备份 Lua 现状并把 `feat/plugin` 上的运行时代码下线
      （留档：`backup/plugins-lua-03056757f`）
- [ ] 桥接协议过目：消息形状、一次调用几次往返、批处理
- [ ] 清单改成 `runtime: "js"` + 入口与资源加载方式
- [ ] 一插件一 WebView 的生命周期：启动、超时、崩溃、卸载、更新回收
- [ ] 能力门控接到 JS 桥（同一套 `PluginCapabilityGate`，不新开一条）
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
