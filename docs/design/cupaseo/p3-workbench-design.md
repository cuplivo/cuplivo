# P3 只读工作台设计冻结

> 依据 `plan.md` §11 P3 行与 §4.1/§6.3（工作台两栏：左目录、右时间线）。本期只读：
> agents 列表 + timeline 订阅展示，不发送、不回复权限（P4）。

## 路由

- `openCodingAgentForAssistant`：未配对 → 配对页；已配对 → **工作台页**（P2 期间暂开设置页，
  P3 在这一处收口切换，`openCodingAgentSettings` 仍直达设置页供列表行/齿轮用）。
- 工作台页 `CodingAgentWorkbenchPage({assistantId})`：桌面三栏（目录 | 时间线 | 详情占位）、
  移动两栏（列表↔时间线栈内切换）。一页一 host，连接相位由 `CodingAgentHostProvider` 回答。

## 数据面（全部走既有纯 Dart 层，不新写协议处理）

| 面 | 入口 | 说明 |
|---|---|---|
| 连接 | `CodingAgentHostProvider.connectionFor(id)`（null 时触发 `probeNow` 并轮询相位） | 每 host 一条活连接，工作台是消费者不是所有者 |
| agents 目录 | `PaseoApi.fetchAgentsInto(DirectorySync)` 首屏 + 后续页 | 按 `workspaceId`/`cwd` 分组只读展示，含状态桶色点、标题回退（title→lastUserMessage→cwd 基名） |
| 时间线 | `PaseoApi.subscribeTimeline` → `TimelineSubscription.replica`；新鲜度 `behind` 时 `fetchTimelineInto(nextAfterPlan)` 补齐 | 显示 `rows + liveHead`（canonical + 直播头），重连恢复走同一路径（验收条「重连后补齐不重复」由 replica 语义保证 + 测试锁定） |
| 实时推送 | `PaseoApi.handlePushMessage` | **缺口修复**：`CodingAgentConnectionFactory.buildConnection` 须把 `onPushMessage` 接到 api 的 handler 上（一处接线，见下） |

### 工厂接线缺口（P3 前置修复，已落地）

`_tryBuild` 建 `PaseoConnection` 时未传 `onPushMessage`，而 `PaseoApi._applyLiveStreamMessage`
是 live 行进 replica 的唯一通道。实现中已查实允许的最小改法：

- `PaseoConnection.onPushMessage` 由私有字段改为公开可写字段（构造参数同名保留，
  现有测试三处构造不受影响）。
- 工厂在 `_tryBuild` 传入转发闭包 `(m) => pushHandler?.call(m)`，槽位在工厂上；
  工作台控制器拿到连接后把 `connection.onPushMessage` 直接绑到
  `api.handlePushMessage`（覆盖转发闭包，一处所有权），订阅关闭时若仍指向自己则清回 null。
  不需要再绕一层工厂槽位——连接字段本身就是槽位。

## 渲染（10 条目 + 11 详情）

- `AgentTimelineRowView` 按 `AgentTimelineItem` sealed 家族穷举 switch：
  user_message（右对齐气泡，纯文本截断）、assistant_message（`MarkdownWithCodeHighlight`，
  `streaming:` 由工具/回合状态派生）、reasoning（可折叠公共组件，默认折叠）、
  tool_call（见下）、todo（任务清单）、error（错误条）、notification（按 level 着色）、
  compaction（分隔条）、plugin（通用卡片：kind + 可折叠 `data` JSON，D5）、
  provider_switch（from→to 条）、unknown（类型名占位，不丢行）。
- **工具展示模型 `ToolCardModel`**（计划 §9 P3 内最小面积）：纯值对象
  `{title, status, summaryLines, codeBlock?, diff?, metaLines}`，两个适配器：
  `ToolCallDetail → ToolCardModel`（本期新增，11 变体全覆盖）与
  `ToolUIPart → ToolCardModel`（本期只写适配但不改聊天页卡片——聊天卡回归由测试表征
  锁定，整卡替换留 P4 后评估，避免 P3 触碰上游热路径）。工作台卡片只吃 `ToolCardModel`。
- `ToolStatusPresentation`：running 转圈/completed 勾/failed 红/canceled 灰，未知状态保真文本。

## 状态管理

`CodingAgentWorkbenchController`（ChangeNotifier，一页一个，页面级 Provider）：
目录加载（首屏/分页/刷新）、选中 agent、订阅生命周期（开→补齐→直播；切 agent 先释放旧订阅）、
相位联动（断开 → 顶部横幅，工作台保留已渲染行）。控制器只依赖
`CodingAgentHostProvider`（取连接）与协议层 api，不直接碰 socket。

## 不做（留后）

- 发送/steer/权限回复/选项控件（P4）；文件树/git/终端（P5）；工作区切换写操作（P5）。
- 聊天页工具卡整卡替换为 `ToolCardModel` 渲染（P4 评估）；桌面三栏在 P3 只做目录+时间线两栏，
  右侧详情栏 P5（文件预览）再加——P3 桌面是两栏，自适应断点在控制器外只影响布局。
- timeline 内搜索、跳到提示（矩阵标 P3 但属只读增强项；本期验收条目为「与 App 并排一致 +
  重连补齐」，搜索留 P3 后段或 P7——写入待办不静默跳过）。

## 测试（§9 三层）

- 单元：`ToolCardModel` 双适配器全变体表；控制器假 api（订阅/补齐/释放/切 agent）相位机。
- 契约：订阅→直播行→断开重连→补齐不重复（假 daemon，复用 P1 夹具口径）。
- widget：工作台两栏渲染、离线横幅、10 条目冒烟（每类一行真模型）、11 详情冒烟。
