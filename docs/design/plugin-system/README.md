# 插件系统：文档地图

> **2026-12-01 起：运行时已从 Lua-in-WASM 换成 WebView + JS。**
> 本目录里 2026-12-01 之前写的主文档（`architecture.md`、`pseudocode.md`、
> `implementation-plan.md`、`runtime-measurements.md`、`r*` 各轮）描述的是 **Lua 内核**，
> 保留作为决策记录，不再代表当前实现。当前形状看：
> `rounds/decisions.md`（每条已定决策）、`rounds/u-runtime-webview.md`（为什么换）、
> `rounds/perf-webview-2026-12-01.md`（并列的性能表）、`CONTEXT.md` 的 Plugins 一节。
> Lua 的代码在 `backup/plugins-lua-03056757f` 分支上，不再维护。

> 给审阅用。**状态**列：`已定` = 轮次里定过；`待批` = 需要你看；`输入` = 只作背景。

## 待你决定（还剩 3 件）

| # | 决定 | 位置 | 我的建议 |
| --- | --- | --- | --- |
| 1 | 首发范围（阅读模式怎么复刻附在评论里即可） | `rounds/r6-scope-samples.md` | 首发 3 个 + hello，其余按 P3/P4 逐批 |
| 2 | 插件列表：紧凑列表 vs 卡片分组 | `rounds/u1-a-compact-list.html` / `u1-b-cards.html` | 紧凑列表 |
| 3 | 页脚位置 | — | 已由 #1187 方案 A 落定：侧栏底部、输入框上方、输入框下方三处，见 [`chat-slots.md`](chat-slots.md) |

已定：运行时（乙，常驻 isolate）、清单与槽位契约（16 能力 / 11 槽位 / 三种形状）。
U2（安装授权卡）与 U4（面板/WebView 页面）只是过目，没有选项要选。

## 主文档

| 文档 | 是什么 | 状态 |
| --- | --- | --- |
| [`architecture.md`](architecture.md) | 目标书 v2：底线、不变量 I1–I10、槽位表、能力表、验收矩阵、非目标、阶段 | 已定（16 能力 / 11 槽位冻结） |
| [`pseudocode.md`](pseudocode.md) | 核心伪代码 v3：dispatch 路径、ABI、前置库六条规则、槽位状态机、能力收口、工具桥、数据、失败模式 | 已定 |
| [`implementation-plan.md`](implementation-plan.md) | P0 移植计划：逐文件处置、`desktop_tab` 陷阱、依赖与二进制、7 处自相矛盾、测试缺口、顺序 | 待批 |
| [`events-and-refresh.md`](events-and-refresh.md) | 事件白名单、攒批投递、invalidate 节流、丢失语义（issue 第 8 条） | 待批 |
| [`chat-slots.md`](chat-slots.md) | 三个会话槽位的位置、inputs、切会话/刷新语义、`cuplivo.ui.invalidate` 与 `footer` 能力口径 | 已定（#1187 方案 A） |
| [`creator-mode.md`](creator-mode.md) | 四个 Creator 工具的契约与安全边界（issue 第 6 条） | 待批 |
| [`tool-result-card.md`](tool-result-card.md) | 工具结果的入口声明、结果 JSON、宿主只渲染的边界 | 已定 |
| [`follow-ups.md`](follow-ups.md) | 11 条推迟项，每条写清接缝在哪个文件/类型、什么信号说明该做了 | 已定（你要求的） |
| [`runtime-measurements.md`](runtime-measurements.md) | 本机 AOT 实测：ABI、每 KB 成本、甲/乙两案对照（249 vs 95 ms）、前置库验证 | 输入（证据） |

## 轮次

决定记录在 [`rounds/decisions.md`](rounds/decisions.md)。

| 轮 | 决定 | 结论 |
| --- | --- | --- |
| 1 | 沙箱后端 | `wasd` + 自建 `lua.wasm`（真 WASM，纯 Dart 解释器） |
| 2 | 插件界面词汇 | 统一到消息 GenUI（`rounds/r2-*`） |
| 2b | Lua 怎么产界面 | 写表 + 前置库生成 DSL（`rounds/r2b-*`） |
| 2c | 重渲染保状态与焦点 | 宿主回填 `setInputs` + 按 id 恢复焦点（`rounds/r2c-*`） |
| 2d | 运行时状态 | **乙｜每插件一个常驻 isolate**（先判甲，补测后改判）。首次 ≈220 ms，稳态 ≈95 ms（6 节点）；序列化器仍编进内核 |
| 3 | 插件数据是否同步 | 跟着设备走（`rounds/r3-a-sync.md`） |
| 3b | 同步的默认值 | 默认同步 + 每插件「仅本机」开关（`rounds/r3b-*`） |
| 4 | 清单扩能力、授权 | 待批（`rounds/r4-manifest-capabilities.md`） |
| 5 | 11 个槽位与三种返回形状 | 待批（`rounds/r5-slot-contract.md`） |
| 6 | 首发范围与 9 个样例 | 待批（`rounds/r6-scope-samples.md`），含一个需要你回答的阅读模式问题 |

## UI

| 页面 | 变体 | 状态 |
| --- | --- | --- |
| 设置→插件列表 | [紧凑列表](rounds/u1-a-compact-list.html) / [卡片分组](rounds/u1-b-cards.html) | 待批 |
| 安装授权卡 | [移动弹层 + 桌面对话框](rounds/u2-install-consent.html) | 待批 |
| 页脚位置 | [输入框上方](rounds/u3-a-footer-above.html) / [贴屏幕底边](rounds/u3-b-footer-below.html) | 待批 |
| 面板页与 WebView | [两种页面的外壳](rounds/u4-panel-webview.html) | 待批 |

## 背景输入（不进主分支）

`.tmp/recon/` 下是侦察原文，已被主文档吸收，仅供追溯：
扩展点清单（904 行）、Lua-in-WASM 可行性、GenUI/存储/同步可复用面、DSH 参考、试验分支逐文件盘点。

## 当前的卡点

1. **R3 待你定**：插件数据跟不跟设备走。
2. **阅读模式复刻**：v3 的实现不在仓库里，需要你描述、给截图/代码，或允许我按"限宽+行高+隐藏操作条"做初版。
