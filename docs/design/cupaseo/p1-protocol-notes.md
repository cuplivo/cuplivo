# P1 协议勘察笔记（hello / server_info / RPC 信封）

> 状态：**勘察笔记**，P1 实现以此为据逐模块对 `ref/paseo/packages/protocol/src/messages.ts`（9370 行，0.20.3 线）核对。
> 参照物版本说明：本地 `ref/paseo` 实测为 0.20.3，plan §3.3 钉死连接代际 0.20.2——差一个 patch，
> 以 0.20.3 源码实测为准实现，P1 契约测试时再决定跟版与否（§7 引言已标注）。

## 1. hello（客户端 → daemon，WS 第一帧）

`WSHelloMessageSchema`（messages.ts:9209）：

```json
{
  "type": "hello",
  "clientId": "<string ≥1>",              // 必填，会话标识
  "clientType": "mobile|browser|cli|mcp|hub",  // WSClientTypeSchema（daemon-clients.ts:4）
  "protocolVersion": 1,                   // 必填；官方客户端硬编码 1（daemon-client-core.ts:8340）
  "auth": {"kind":"password","password":"…"}
        | {"kind":"localCredential","token":"…"},   // 可选，无密码时省略
  "appVersion": "<string>",               // 可选，仅展示
  "capabilities": { "<cap>": true, ... }, // 可选，只声明已实现项（见 §3）
  "sessionPermissions": [...],            // 可选，预留
  "clientInfo": {...}                     // 可选（platform/appKind/osName/osVersion/deviceModel）
}
```

- Cuplivo 客户端应报 `clientType: "mobile"`（app 客户端语义，daemon 据此向移动端少发桌面专属内容面）。
- `hello.rejected`（:9282）：`{type:"hello.rejected", reason:<string ≥1>, accepts?:[], message?:string}`。
  已知 reason：`password_required` / `incorrect_password` / `incompatible_protocol`。
  客户端声明 `evolvable_hello_rejection` 时 daemon 可发开放 reason + `accepts` + 人话 `message`；
  否则仅 `["password"] | []`。**该拒绝不重连**（§4.4）。

## 2. server_info（握手成功信号）

`ServerInfoStatusPayloadSchema`（:4348），到达即 connected：

- 必填：`status:"server_info"`、`serverId`（非空字符串）。
- 常用：`hostname`、`version`、`machineKind`（可空的自由字符串）、`protocolVersion`（int，可选）、
  `passwordConfigured` / `passwordManagedByEnv` / `localCredentialAuth`（布尔，可选）。
- `features`：布尔 map（~120 个键，均为 optional boolean；另有 `frameCodecs: string[]`）。
  **必需集合**（P1 冻结为 `server_requirements.dart`，缺一 → needsUpgrade）：
  `ownedSubscriptions`、`timelineFreshnessCheck`、`wholeTurnTimeline`、`providerOptionControls`、
  `relayProtectedSecurity`（仅 relay 路径，direct 路径不要求——见 plan §4.4）、以及计划 P1 服务的：
  `directorySync`（目录增量同步）、`type: "terminal-restore-modes"` 等终端键（注意这批是连字符键名）。

## 3. 客户端 capabilities（hello.capabilities，`CLIENT_CAPS`，client-capabilities.ts）

共 27 个导出常量。P1 **真实实现后**才声明（对应模块落地时开启，真机/CI 契约测试兜底）：

| cap（线名） | 开启期 | 说明 |
| --- | --- | --- |
| `owned_subscriptions` | P1 | 订阅按 registration 表重登 |
| `explicit_event_subscriptions` | P1 | 只收已订阅事件 |
| `selective_agent_timeline` | P1 | 只收正在看的 agent 流 |
| `hello_rejection` + `evolvable_hello_rejection` | P1 | 开放式拒绝文案 |
| `timeline_replacement_invalidation` | P3 | replacement 整页重取 |
| `timeline_rewind_operations` | P3 | rewind 事件 |
| `timeline_notifications` | P3 | notification 条目 |
| `plugin_timeline_items` | P3 | plugin 条目（通用卡片） |
| `timeline_provider_switches` | P3 | provider_switch 条目 |
| `reasoning_merge_enum` | P3 | reasoning 合并枚举 |
| `custom_mode_icons` | P4 | 模式图标 |
| `all_providers` | P4 | provider caps 全量（选项控件依赖） |
| `background_agents` | P5 | 后台 agent 条目 |
| `provider_subagents` | P5 | provider 子 agent |
| `project_updates` | P5 | project 增量推送 |
| `projected_subagent_timeline` | P5 | 子 agent 投影时间线 |
| `compact_provider_snapshots` + `provider_snapshot_references` | P6 | provider 快照增量 |
| `plugin_binary_payloads` | P6 | 0x21 plugin 二进制 |
| `workspace_setup_blocked` / `workspace_setup_observation` | P5 | setup 状态 |
| `terminal_reflowable_snapshot` / `terminal_chunked_replay` | P5 | 终端回放（replay 另需 §4.3 frame 协商） |
| `agent_active_turn_behaviors` | P4 | interrupt/steer/queue |
| `browser_host` | P6 | 浏览器反向驱动（值是 capabilities 对象，非布尔） |
| `binary_chunking_v1` / `frame_codecs` | P5 | 大帧（第一版不声明，plan §4.3） |
| `workspace_waiting_status` | P5 | workspace waiting 状态（0.21.0 才有，0.20.x 不声明） |

未实现的一律不声明（daemon 据此少发对应消息）。

## 4. RPC 信封

- 入站/出站统一裹 `{"type":"session","message":{...}}`（WS 层），内层是 `type` 判别联合。
- 请求带 `requestId: string`；响应 `payload.requestId` 回指。超时表按 RPC 类别分档（P1 rpc 模块）；
  推送型消息（无 requestId）直接进状态层分发。
- 代表形：`fetch_agents_request`（`scope`、`includeBackground`、`filter`、`order`、`sort[]`、`limit`/`cursor`——
  以 schema 为准逐字段移植）→ `fetch_agents_response`（`payload: {requestId, subscriptionId?, entries[], pageInfo, sync?}`）。
- 新 RPC 用 dotted 名（`agent.timeline.set_subscription.request`），旧 flat 名双轨并存；
  **协议层只用 dotted**（§7 冻结结论），flat 名仅在契约夹具里保留出处。

## 5. 连接生命周期参数（照搬官方客户端常量）

`ref/paseo/packages/client/src/daemon-client-core.ts`：

| 参数 | 值 | 位置 |
| --- | --- | --- |
| 连接超时（hello→server_info） | 15 000 ms | `DEFAULT_CONNECT_TIMEOUT_MS` |
| 心跳间隔 / 超时 | 10 000 / 15 000 ms | `LIVENESS_HEARTBEAT_INTERVAL_MS` / `_TIMEOUT_MS` |
| 连续失败重连阈值 | 2 | `LIVENESS_FAILURE_RECONNECT_THRESHOLD` |
| 回前台窗口 | 2 × 5 000 ms（连续两窗无入站帧即重连） | `FOREGROUND_LIVENESS_TIMEOUT_MS` |
| 退避 | `min(1500·2ⁿ, 30000)` ms | `DEFAULT_RECONNECT_BASE/MAX_DELAY_MS` |
| 会话 RPC 默认超时 | 60 000 ms | `DEFAULT_SESSION_RPC_TIMEOUT_MS` |
| 发送消息超时 | 150 000 ms | `SEND_AGENT_MESSAGE_TIMEOUT_MS` |
| liveness 探针 | WS `{"type":"ping"}` / `{"type":"pong"}`；单飞（同时只有一个 probe 在途，latency 测量可加入）；探针窗口内收到任何入站帧即算存活；回前台窗口若跨二次挂起（`> timeout + 2000ms`）作废不计数 | :3020-3080 |
| 焦点心跳（session 内） | `{type:"client_heartbeat", deviceType:"mobile", focusedAgentId, focusedTerminalId, lastActivityAt, appVisible, appVisibilityChangedAt?}` | `sendHeartbeat` :2915 |

## 6. 时间线同步入口（P1 sync 模块的对接面）

- 游标：`AgentTimelineCursorSchema = {epoch: string, seq: int ≥0}`（messages.ts:2302）。
- 取页：`fetch_agent_timeline_request`：`direction: tail|before|after`、`cursor`、`limit`（0 = 全窗口）、
  `projection: projected|canonical`（默认 projected）、`wholeTurns`（tail/before 保整轮；after 增量）、`mergeWindow`。
- 订阅：`agent.timeline.set_subscription.request {agentIds[], requestId, cursors?: {agentId: cursor}}`
  → `.response {subscriptionId?, agentIds[], requestId, timelines?: {agentId: "current"|"behind"}, agents?: {agentId: snapshot}}`。
  `current` = daemon 已加载该 agent、epoch 一致且游标在头部；未加载也算 `behind`。freshness check 依赖 `timelineFreshnessCheck` feature。
- 事件：`agent.timeline.replacement`（:5676，触发整页重取）、`agent.timeline.rewind`（:5686，退役区间）。
- attention：`agent_attention_required`：`payload.{subscriptionId?, agentId, reason: finished|error|permission, timestamp, shouldNotify, notification?.{title, body, data.{serverId, workspaceId?, agentId, reason}}}`。

## 7. 帧层与二进制 opcode（P1 frame 模块对接面）

- WS 消息上限：直连 100 MiB、relay 32 MiB（`websocket-message-limit.ts`，超限以 1009 关连接）。
- `0x31` frame-transport（`frame-transport.ts`，connection-scoped，位于加密层之上）：头 4 字节
  `[0x31][version=1][kind][flags]`，flags = `START 1 | END 2 | ENCODED 4`；codec `deflate-raw`，
  默认只压 ≥1024 字节帧；协商规则 = 取服务端广告顺序里第一个双方共有的 codec ID。
- 二进制 opcode 分域（`binary-frames/`）：终端 `0x01–0x08`（Output/Input/Resize/Snapshot/Restore/ReplayBegin/ReplayData/ReplayEnd）、
  文件 `0x10–0x12`（FileBegin/FileChunk/FileEnd）、plugin `0x20–0x22`（Event/Output/Input，整段 `0x20–0x2f` 归 plugin）、
  host route `0x30`（不实现，仅保真跳过）、diff `0x40–0x42`（Begin/Bodies/End，`0x40–0x4f` 预留 diff）。
  demux（`demux.ts`）必须对未知 opcode 保真跳过。

## 8. 数据模型轮廓（P1 models 模块对接面）

来源 `agent-types.ts`（纯 TS 类型，线格式以 `messages.ts` 的 `AgentTimelineItemPayloadSchema` 复核）：

- `AgentTimelineItem` 共 10 变体：`user_message{text, messageId?, clientMessageId?, images?: UploadedImage[]}`、
  `assistant_message{text, messageId?}`、`reasoning{text}`、`tool_call`、`todo{items: AgentTaskItem[]}`、
  `error{message}`、`notification{level: info|warning|error, message}`、`compaction{status: loading|completed, trigger?, preTokens?}`、
  `plugin{id, pluginId, kind, version, data: JsonValue}`、
  `provider_switch{fromProvider, toProvider, fromModel?, toModel?, fromSessionId?, toSessionId?, context{includedItems, truncated, charCount, budgetChars}}`。
- `tool_call` = `{callId, name, mcp?, detail, metadata?, agentMessage?}` + `status: running|completed|failed|canceled`；
  `ToolCallDetail` 共 11 变体：`shell{command, cwd?, output?, exitCode?}`、`read{filePath, content?, offset?, limit?}`、
  `edit{filePath, oldString?, newString?, unifiedDiff?}`、`write{filePath, content?}`、
  `search{query, toolName?: search|grep|glob|web_search, content?, filePaths?, webResults?, annotations?, numFiles?, numMatches?, durationMs?, durationSeconds?, truncated?, mode?}`、
  `fetch{url, prompt?, result?, code?, codeText?, bytes?, durationMs?}`、
  `worktree_setup{worktreePath, branchName, log, commands[{index, command, cwd, log, status, exitCode, durationMs?}], truncated?}`、
  `sub_agent{subAgentType?, description?, childSessionId?, log?, actions?}`、`plain_text{label?, text?, icon?}`、
  `plan{text}`、`unknown{input, output}`。未知 detail.type 走 `unknown` 展示模型（保真丢弃计数）。
- 提示内容块：`AgentPromptContentBlock = text | image{data, mimeType} | AgentAttachment`（附件 7 变体见 §7 矩阵提及/附件行）；
  `AgentPromptInput = string | block[]`。

- 目录增量同步（`DirectorySyncMetadataSchema`，messages.ts:1562）：`{generation: string, headSeq: int≥0, mode: snapshot|changes, reason?: no_cursor|generation_changed|cursor_expired|changes_too_large, removals[]}`；
  条目带 `syncSeq`（positive int）；分页 `pageInfo{nextCursor, prevCursor, hasMore, totalCount?}`。
  副本算法：mode=snapshot 或无游标 → 全量替换；changes → removals 先行再 upsert，游标推进到 headSeq。
- Agent 快照（`AgentSnapshotPayloadSchema`，:1055）：`{id, provider, cwd, workspaceId?, model|null, features?, options?, controls?, thinkingOptionId?, effectiveThinkingOptionId?, createdAt, updatedAt, lastUserMessageAt|null, status, backgroundWork?, waitingOn?, activeTurn?, nextTurnPending?, capabilities, currentModeId|null, availableModes[], pendingPermissions[], persistence|null, runtimeInfo?, usageScopeKey?, lastUsage?, sessionMetrics?, lastError?, title|null, labels{}, metadata?, requiresAttention?, attentionReason?|null, attentionTimestamp?|null, archivedAt?|null, providerUnavailable?, internal?, background?}`。
  状态枚举（`agent-lifecycle.ts`）：`initializing|idle|running|error|closed`；状态桶派生见 `agent-state-bucket.ts`（`deriveAgentStateBucket`）。

## 9. host-target 解析（P1 transport/api 对接面）

`parseHostTarget`（`host-target.ts`）把任意连接串归一成 `{kind: ssh|socket, url, socketPath?, password?, offer?, description}`：

- `ssh://` → ssh 目标（P6 桌面才实现拨号）。
- `relay://`、`#connect=`、配对 URL（`#offer=`）→ relay 目标（带 offer）；offer schema
  `ConnectionOfferV2 {v:2, serverId, daemonPublicKeyB64, relay:{endpoint, useTls?}, minimumSecurityMode?: "protected"}`。
- `unix://`、`pipe://`、绝对路径、`~`、`\\.\pipe\` → socketPath；url 拼 `ws+unix://<path>:/ws`（pipe 用 `ws://localhost/ws`）。
- `tcp://host:port` → `buildDaemonWebSocketUrl`（`ws(s)://host:port/ws`），uri 可带 password query。
- `ws(s)://…` 原样（`/` 路径补 `/ws`，password query 摘出单独走 auth，description 只取 origin 不回显 query）。
- 裸 `host:port` 或纯数字端口 → `tcp://127.0.0.1:<port>`；endpoint 正则 `[A-Za-z0-9_][A-Za-z0-9_.-]*|\[[0-9a-fA-F:.]+\]:[1-9][0-9]{0,4}` 单一 authority。
- 本地性判定 `isLocalWebSocketUrl`：`ws+unix:` 或 host ∈ {localhost, *.localhost, ::1, 127.0.0.0/8}。
- relay URL（`buildRelayWebSocketUrl`）带 `serverId/role/v=2`，不带 Authorization（P0 结论一致）。
- 凭据纪律：所有错误与 description 永不回显 password（§8 安全条的线层落点）。

- RPC 关联与错误（`daemon-client-core.ts` `sendRequest`/`sendCorrelatedRequest`）：请求经 owned-subscription `prepareRequest` 包装后发出，
  等待器同时匹配「预期 responseType 且 `payload.requestId` 相符」与 `rpc_error`（`payload.requestId` 相符）；
  `rpc_error.payload = {requestId, requestType?, error: string, code?}`（messages.ts:4696）。
  等待在发送（含背压排队）期间计时，超时默认 60 s（类别超时见 §5）；断线时全部 pending 等待者以
  `DaemonConnectionError("Connection lost before message could be sent")` 拒绝，排队未发请求单独拒绝。

- Owned subscriptions（`client/src/connection/owned.ts`，`ConnectionSubscriptions` 扩展）：本地稳定 handle
  （`owned.observe(request, signal?, requestFailed?)` → `{subscriptionId|null, ready, subscribe, release}`）；
  服务端在 snapshot 里下发 `subscriptionId`，路由表按 id 分发 update/binary，observer 异常经 `host.failed` 上报不静默吞。
  bootstrap 期间 update 先缓冲（上限 128，溢出整批丢弃并标记 overflow）；断线 `disconnected()` 清空路由并递增 generation，
  重连后按注册表重新登记（generation 对不上号的迟到回调一律丢弃）；bootstrap 失败走 `requestFailed` 回调并自动释放。
  `prepareRequest` 为发送路径的订阅登记点。P1 在 `connection/` 里照此实现 Dart 版注册表。
  路由判定：`owns(msg)` = payload 带字符串 `subscriptionId` 且在路由表内；snapshot 本身不回放给已有 observer
  （`Object.is(payload, snapshot)` 跳过）；binary 帧无人订阅时才进缓冲（避免持有每一帧）；新 observer 加入且 overflow 时
  先释放旧 id 再重新 `start()`；`restore()` 仅置 connected 并逐个 `start()`（已在册的不会重复 bootstrap）。

## 10. P1 模块顺序（对 §4.1 目录）

transport（接口+direct_ws+unix/pipe）→ connection（hello/server_info/心跳/退避/owned registry）→
rpc（关联/超时/error 映射）→ models+sync（timeline 副本 + 目录同步）→ api（agents 只读子集先行）→
frame（二进制 demux，终端/文件/plugin/diff 分域）→ relay E2EE 包装器（复用 P0 crypto）。
验收：真实 daemon 连接→server_info→列 agents→订阅一条 timeline→断线重连恢复（CI 独立 workflow，`p0-daemon-integration.md`）。

## 11. 0.20.2 ↔ 0.20.3 差异审计（契约测试轮）

> 审计日期：2026-12-11。比对基线（三方交叉，不以单一来源为准）：
> ① npm tarball `@getpaseo/protocol@0.20.2` 与 `@0.20.3` 的 `dist/*.js`（含 `messages.js` 全量 diff）；
> ② `ref/paseo` git 的 `v0.20.2` tag（`packages/protocol/src/**`）；
> ③ `ref/paseo` 的 0.20.3 release 提交 `1f441b732`（"reconcile 0.20.3"）及其之后的 `HEAD`（`e33782873`，0.20.4 线）。
>
> **关键溯源结论（先说，因为影响下表每一行的时间戳）**：三方比对后确认 ——
> npm 上发布的 `@getpaseo/protocol@0.20.3` tarball **不是** release 提交 `1f441b732` 那棵树编出来的：
> 它的 `messages.js` 只含 `McpToolIdentity` / `fetch_workspace` / `discoveryQuery` / `refreshDeferred` /
> `totalCount`，缺 `waitingOn` / `heartbeatCount` / `nextTurnPending` / `toolPolicyEvaluation` /
> `archivedAgentsFilter` / `workspaceArchiveList` / `dispatchedIds` / workspace `"waiting"` 桶 /
> `NativeToolRef`——符号集与 release 线上更早的 `39340edf8` 一致。也就是说：**npm 的 0.20.3
> protocol 比 git 的 0.20.3 release 树少了后半批功能**（那批功能虽进了 `1f441b732`，注释却自标
> "added in v0.21.0"——见下第 4、7 行）。而当前工作区的 `ref/paseo` 源码是 release 之后的主线
> `HEAD`，比 npm 0.20.3 又多了 plugin `set_required` 一批（注释自标 v0.20.4）。
> 所以「0.20.2 → 0.20.3」这一步的真实线格式变化，**只有 npm2→npm3 那 46 行 diff**；git 的
> `v0.20.2..1f441b732` 全量（146 行 `messages.ts`）是「0.20.2 → 0.21.0 预入树」的口径，
> 两者不可混。下表每行都标明变化落在哪一段区间，并给出对 Dart 的结论。
> Dart 侧消费面以 `lib/core/services/paseo_client/`（P1 已提交）为据逐字段核对。

### 11.1 差异表（P1 实际消费面）

影响列图例：**无** = Dart 不读 / 容忍缺失，不需改；**需改** = 0.20.2 上会读到与实现假设不符的值；
**需 feature gate** = 只有特定 `server_info.features` / hello capability 协商后才可打开。

| # | 文件 / 符号 | 0.20.2 → 0.20.3 变了什么 | 对 Dart 客户端的影响 | 结论 |
| --- | --- | --- | --- | --- |
| 1 | `messages.ts` `AgentPermissionRequestPayloadSchema` / `ToolCallBasePayloadSchema` 的 `mcp`（`McpToolIdentitySchema {server, tool}`） | npm 2→3 **新增**（`779d6c129`）。0.20.2 的 tool_call / permission 请求没有 `mcp` 字段；0.20.3 起 daemon 在 MCP 工具调用与审批卡上填 `{server, tool}` | Dart `timeline_item.dart` 已有 `McpToolIdentity.fromWire`（容忍 null），`ToolCallItem.mcp` 可空——0.20.2 恒为 null，只是不显示 server 名，不影响结构 | **无**（仅展示信息缺失） |
| 2 | `messages.ts` `AgentDirectoryFilterSchema`（`query` / `workspaceId` / `cwd` / `archivedOnly` / `excludeSubagents`）+ `FetchAgentsRequest` 的 `order` + sort key `archived_at`；`FetchWorkspacesRequest.filter.cwd` | npm 2→3：`query/workspaceId/cwd`、`order`、`discoveryQuery` feature 加入；`archivedOnly/excludeSubagents/archived_at` 只在 git release 树（gate `archivedAgentsFilter`，自标 v0.21.0），npm 0.20.3 也无 | Dart `fetchAgents` 只发 `generation/afterSeq/page{cursor,limit}`，不发新 filter 键；且我方从不声明 `archivedAgentsFilter`，老 daemon 忽略未知键（zod 默认 strip）——双向安全 | **无**；将来若用发现查询，须按 `features.discoveryQuery` / `archivedAgentsFilter` gate（**需 feature gate**，届时再做） |
| 3 | `messages.ts` 新 RPC `fetch_workspace_request` / `fetch_workspace_response`（单工作区详情：`{workspaceId}` → `{workspace\|null, error\|null}`） | npm 2→3 **新增整对 RPC**（`39340edf8` 的 MCP `inspect_workspace` 工具配套） | Dart P1 未实现该 RPC（`api/paseo_api.dart` 只有 fetch_agents/fetch_timeline 等） | **无**（未消费面；P5 做工作区详情时直接按 0.20.3 形实现即可，0.20.2 daemon 收到未知 type 由 server 侧拒） |
| 4 | `messages.ts` `WorkspaceStateBucketSchema` 加 `"waiting"` + `AgentSnapshotPayloadSchema.waitingOn` / `AgentListItemPayloadSchema.waitingOn` / `WorkspaceDescriptorPayload.waitingOn` + `AgentBackgroundWorkSummarySchema.heartbeatCount` | **git release 树新增、npm 0.20.3 没有**（`4410b0515` + `c107054f3`，注释自标 v0.21.0）。release 树 server 已计算并下发（`workspace-directory.ts` 调 `deriveAgentStateBucket`），但未声明 `workspace_waiting_status` 能力的客户端由 `workspace-waiting-status-compat.ts` 把 `"waiting"` 改写回 `"running"` | Dart `AgentSnapshot.waitingOn / nextTurnPending / AgentBackgroundWork.heartbeatCount` 均为 `wireIntOrNull` 容忍型：0.20.2 上恒 null，`getAgentWaitingOn` 的等价回退（`runningCount ?? count`）在 Dart 侧尚未实现派生桶时无碍。工作区 `status` Dart 尚未建模；一旦建模，未声明该 capability 时 0.20.3-release daemon 已替我们降级为 `"running"`，不会投毒 | **无**（须守住一条纪律：**不要声明 `workspace_waiting_status`**，等 P5 工作区 UI 时再按 capability 一并打开）。另注：npm 0.20.3 daemon 根本不发 `"waiting"`，两边都安全 |
| 5 | `messages.ts` `ServerInfoStatusPayloadSchema.features` 四个新键：`discoveryQuery`（npm 2→3 有）/ `toolPolicyEvaluation`、`archivedAgentsFilter`、`workspaceArchiveList`（仅 git release 树，自标 v0.21.0） | features 是布尔 map，新增键为纯加法 | Dart `server_requirements.dart` 只查 P1 必需五键（`ownedSubscriptions`、`timelineFreshnessCheck`、`wholeTurnTimeline`、`providerOptionControls`、`directorySync`）+ relay 路径 `relayProtectedSecurity`。四方核对：这六键在 npm2 / npm3 / git 三方都在场且键名未变。新增四键 Dart 一律不读、不 gate | **无**（gate 集合本身未经版本污染） |
| 6 | `messages.ts` `ProviderUsageBalanceSchema.shortLabel` + `UsageReportEntrySchema.refreshDeferred {reason, retryAt}` | npm 2→3 **新增**（`12346` + `12518`：限流时保留旧用量读数 + 余额短标签） | Dart P1 不消费 usage 面（P6 才做 provider 用量） | **无**（未消费面） |
| 7 | `agent-types.ts` `ToolPolicy`（`preapproved: ToolRef[]` 加 `NativeToolRef {kind:"tool", name}`、`unmatched: ask\|deny`、`denyMessage`）+ `agent.create` 的 `toolPolicyUnsupported` 错误码注释 + features `toolPolicyEvaluation` | **仅 git release 树**（`39d771230`，自标 v0.21.0）；npm 0.20.2 与 npm 0.20.3 的 `ToolPolicySchema` 都是旧形 `{preapproved: McpToolRef[]}`，逐字节相同 | Dart P1 完全不发送 `toolPolicy`（`CreateAgentParams` 无此字段，grep 零命中） | **无**（未消费面；注意这条同时证明「npm 0.20.3 的 server 若真按 release 树跑，其 protocol 包落后于自身 server 源码」——见 11.3 的跟版警告） |
| 8 | `messages.ts` `AgentQueuePromoteResponsePayload.dispatchedIds?` | 仅 git release 树（`8e6744aca`）；npm 两版均无 | Dart 未消费 queue 面（P4） | **无** |
| 9 | `messages.ts` 新 RPC `workspace.archive.list.request/response`（`ArchivedWorkspacePayload`） | 仅 git release 树（`879f0391e`/`002c5cb13`，gate `workspaceArchiveList`，自标 v0.21.0）；npm 两版均无 | Dart 未消费（P5） | **无** |
| 10 | `agent-types.ts` `AgentStreamEvent` 的 `turn_completed` / `turn_canceled` 加 `nextTurnPending?`；`AgentSnapshotPayloadSchema.nextTurnPending?` | 仅 git release 树；npm 两版均无 | Dart `AgentSnapshot.nextTurnPending` 为 `wireBoolOrNull`，`paseo_api.dart` 的 `withSyncSeq` 拷贝已保此字段——0.20.2 上恒 null，语义（是否还有下一轮排队）缺失但不致错 | **无** |
| 11 | `client-capabilities.ts` 新增 `workspaceWaitingStatus: "workspace_waiting_status"` | git release 树新增（自标 v0.21.0），官方 client 已在 hello 声明；**npm 0.20.3 的 `client-capabilities.js/.d.ts` 里没有这个键**（与 release 树不一致的又一处） | Dart `PaseoClientCapabilities.implemented` 只声明 P1 五键，未声明该键——正确。结合第 4 行：声明了会让 0.20.3-release daemon 真发 `"waiting"`，而我们的 Dart 工作区模型还没接 | **无**（保持不声明） |
| 12 | `tool-name-normalization.ts` / `tool-call-display.ts` / `paseo-tool-presentation/*` 的 `isPaseoToolName(name, mcp?)` 签名扩展、新文件 `mcp-tool-name.ts`（`parseMcpToolName`）、`agent-state-bucket.ts` 的 `getAgentWaitingOn` 等派生函数 | 线格式不变（纯本地派生逻辑）；`mcp-tool-name.ts` 是 npm 2→3 唯一的新增文件 | Dart models 层是 wire 直读，无对应派生代码；P3 做展示层（tool-call 标题/`server.tool` 标签）时按 0.20.3 形抄即可 | **无**（非线格式，不影响与 0.20.2 daemon 的互通） |
| 13 | **真机套件已走通面**：hello / server_info / providers 快照（`get_providers_snapshot_*`）/ `fetch_agents_*` / `agent.create.*` / `send_agent_message_*` / `fetch_agent_timeline_*` / `AgentTimelineItemPayloadSchema` / `ToolCallDetailPayloadSchema`（11 变体）/ `AgentSnapshotPayloadSchema` / `DirectorySyncMetadataSchema` / 权限三件套（`agent_permission_request` / `agent_permission_response` / `agent_permission_resolved`）/ `agent.timeline.set_subscription.*` / `subscription.release.*` / `create_terminal_request` / `subscribe_terminal_request` | 三方（npm2 / npm3 / gitHEAD）逐符号核对：**全部在场，键名与必填性未变**。`messages.ts` 的 2→3 全量 diff（146 行）中**没有一处**落在这些 schema 的已有字段上——全部是「新增 optional 字段 / 新增 RPC / 新增枚举值」纯加法；且其中属于套件面字段的只有第 1 行的 `mcp`。Providers 快照的 `ProviderSnapshotEntrySchema`、timeline 页结构（`window/startCursor/endCursor/entries/retirements`）、游标 `{epoch, seq}` 在两版间逐字节一致 | 真机套件已在 0.20.2 全绿与此吻合：Dart 是按 HEAD 源码写的、字段多为 optional 容忍读，0.20.2 缺的都是新加 optional 字段（`mcp`、`waitingOn`、`nextTurnPending`、`heartbeatCount`、`totalCount`），读取即 null，无一处「必填字段改名/删除」 | **无——0.20.2 钉版对已走通面安全** |
| 14 | `binary-frames/` 全部（`terminal-wire` 0x01–0x08、`file-transfer-wire` 0x10–0x12、`plugin` 0x20–0x22、`host-route` 0x30、`diff` 0x40–0x42 含 LEB128 与样式表、`demux`）+ `frame-transport.ts`（0x31 头 `[version=1][kind][flags]`、`deflate-raw`、≥1024B 压缩阈值、协商顺序）+ `chunked-transport.ts` / `node-frame-codec.ts` / `web-frame-codec.ts` / `websocket-message-limit.ts`（直连 100MiB / relay 32MiB） | **零变化**：npm2 与 npm3 的对应 `dist/*.js` 逐字节相同；git `v0.20.2..1f441b732` 与 `1f441b732..HEAD` 的这批 src 文件均无 diff | Dart `frame/binary_demux.dart`（含 LEB128 守卫 ≤8 字节、安全整数上限，与 ref 同款）与 `frame/frame_transport.dart` 直抄自这批文件——在 0.20.2 daemon 上收到的 opcode/编解码与 0.20.3 完全一致。Dart 未协商 `frameCodecs`（`ENCODED` 帧 fail-closed），与版本无关 | **无** |
| 15 | `connection-offer.ts` / `connection-offer-wire.ts`（offer v2：`{v:2, serverId, daemonPublicKeyB64, relay:{endpoint,useTls?}, minimumSecurityMode?}`、配对 URL `#offer=` 编解码）+ `host-target.ts`（`ssh://` / `relay://` / `#connect=` / `unix://` / `tcp://` / `ws(s)://` 归一化、endpoint 正则、`isLocalWebSocketUrl`）+ `daemon-endpoints.ts`（`buildDaemonWebSocketUrl` / `buildRelayWebSocketUrl` 带 `role/v=2`、不带 Authorization） | **零变化**（同第 14 行：npm 逐字节相同、git 两段区间均无 diff） | Dart `transport/host_target.dart` + `transport/daemon_endpoints.dart` 的解析面在 0.20.2 上无需改动；凭据不回显纪律亦未变 | **无** |
| 16 | Relay E2EE 握手（`packages/relay`，不在 protocol 包内）：`e2ee_hello`/`e2ee_ready`、`protected` 的 `[0x01,0x01]` 参数、Noise_NK 派生、`binaryCiphertext` 能力、1000ms 重发、`4002` 拒绝降级、65513 分块上限 | `packages/relay` 在 `v0.20.2..1f441b732` 仅 `package.json` 版本号一行变化，`src/**` 零 diff；`1f441b732..HEAD` 亦零 diff | Dart `transport/relay_protected_transport.dart` + `crypto/` 两文件实现的就是这套线形，0.20.2/0.20.3 relay 行为相同 | **无** |
| 17 | unix socket 帧（`ws+unix://<path>:/ws` 的裸 WS 帧：FIN/opcode 0x1/0x2/0x8/0x9/0xA、126/127 扩展长度、掩码位处理） | protocol 包内无此面（daemon 侧用 `ws` 库的 unix 支持，线形即标准 WS over AF_UNIX）；`node-frame-codec.ts` 两版逐字节相同 | Dart `transport/unix_socket_transport.dart` 手写帧编解码，与版本无关 | **无** |
| 18 | `messages.ts`（HEAD-only，0.20.4 线，已在当前 `ref/paseo` 工作树内）：`plugin.set_required.request/response` + features `pluginRequired` + `PluginListItem.required?` + `plugin-config.ts` 的 `required?` + `plugin-registry.ts` 的 `tag?` / `requirements.app?` / `schemaVersion` 放宽为 int + `daemon.get_status.request.forceRefresh?` + `PluginNotificationOpenTargetSchema` 改为「已知三型 ∪ 开放 string」 | npm 0.20.3 tarball **没有**这一批（`plugin.set_required` / `pluginRequired` 在 npm3 中为 False）；`forceRefresh` 两版 npm 都有、非新增 | Dart P1 未消费 plugin 管理面与 `daemon.get_status`；`PluginNotificationOpenTarget` 的开放化是纯放宽。**提醒**：本仓协议笔记 §1–§10 的行号引用是对 HEAD 源码的，P6 做 plugin 时须以真 daemon 版本（0.20.2）的 schema 为准重核，不能照 HEAD 抄 `set_required` | **无**（P1 面）；P6 时 **需 feature gate**（`pluginRequired`）后再打开 |

### 11.2 (a) 真机套件面在 0.20.2 上有没有字段名/缺失问题

**没有。** 证据链：

1. npm2→npm3 的 `messages.js` 全量 diff 只有 8 处 hunk（`McpToolIdentitySchema` 与其两处挂载、
   `AgentDirectoryFilter` 三键、`FetchAgentsRequest.order`、`FetchWorkspacesRequest.filter.cwd`、
   `FetchWorkspace*` 整对 schema、`features.discoveryQuery`、workspace 描述符的 `branch/baseBranch/updatedAt`、
   两处 `pageInfo.totalCount`、`ProviderUsageBalance.shortLabel`、`UsageReportEntry.refreshDeferred`）——
   无一处是改名、删字段、收紧必填或改枚举。
2. git 全量口径（`v0.20.2..1f441b732`，146 行）同样全是纯加法：新增 optional 字段、新 RPC、
   新枚举值 `"waiting"`、新 feature 键、新 capability 键。唯一非加法的是 `ToolPolicy.preapproved`
   元素类型从 `McpToolRef[]` 扩成 `ToolRef[]`（并集加宽，旧元素仍合法）。
3. Dart 侧对这些新字段的读取全部是 `wireIntOrNull / wireBoolOrNull / == null` 容忍型
   （`agent_snapshot.dart` 的 `waitingOn/nextTurnPending/heartbeatCount`、`timeline_item.dart` 的 `mcp`），
   0.20.2 不发这些字段时读出 null，与真机套件全绿的事实一致。反向亦安全：Dart 从不发送
   0.20.2 没有的键（`createAgent` 不发 `toolPolicy`，`fetchAgents` 不发新 filter 键），
   老 daemon 的 zod 解析默认 strip 未知键。

### 11.3 (b) Dart 写了但真机套件没走的面，有没有版本差异

逐项结论：**没有会咬人的差异**，但有一处版本归属必须说清——

- **relay 握手细节**（`e2ee_hello` 载荷、Noise_NK、`binaryCiphertext`、`4002`）：relay 包两代零 diff
  （第 16 行）。Dart 实现在 0.20.2 relay 上与 0.20.3 无区别。
- **frame `0x31`**：`frame-transport.ts` 两代逐字节相同（第 14 行）。Dart 的接收侧组装/校验逻辑
  与版本无关；唯一须注意的是协商面——`binaryChunkingV1` feature 两版都在场，Dart 的
  `enabled` 跟随该 feature 的逻辑不需要版本分支。
- **diff LEB128**（`0x40–0x42`、`_DiffReader` 的 ≤8 字节/安全整数守卫、23 种样式）：`diff.ts`
  两代逐字节相同（第 14 行）。无差异。
- **unix socket 帧**：无版本面（第 17 行）。无差异。
- **terminal 三件套**：`create_terminal_request` / `subscribe_terminal_request` 等 RPC 名及其
  payload 形在两版间未变（第 13 行符号核对覆盖）；终端二进制走第 14 行的 `terminal-wire`，亦未变。
  Dart 尚未写 terminal API（P5），届时以 0.20.2 的 `messages.ts` schema 为准即可，无需等跟版。

### 11.4 结论：0.20.2 钉版仍安全，建议维持（暂不跟版 0.20.3）

**0.20.2 钉版仍然安全，无需为 P1 跟版 0.20.3；最新版本本身的"0.20.3 protocol"还存在归属混乱，不值得现在跟。**

理由（三条，按分量排序）：

1. **P1 消费面在 0.20.2→0.20.3 之间只有纯加法、新字段全是 optional**（第 13 行：套件面字段名/
   必填性零变化；第 1/2/6 行：npm 2→3 的全部新增）。Dart 按 HEAD 写的代码在 0.20.2 上唯一
   "缺失"的是 `mcp`、`waitingOn`、`nextTurnPending`、`heartbeatCount`、`totalCount` 这几个
   optional 字段，读取即 null，不构成兼容问题。这与 0.20.2 真机套件已全绿互相印证。
2. **版本归属混乱使"跟版 0.20.3"没有明确靶子**：npm 的 `@getpaseo/protocol@0.20.3` tarball 落后于
   git release 树 `1f441b732`（缺 waiting 一批，符号集停在 `39340edf8`）；而 git release 树的那批
   功能自标 v0.21.0、`HEAD` 又额外多了 v0.20.4 的 plugin `set_required`。若按 npm tarball 跟版，
   Dart 最多多收到 `mcp` 和 `discoveryQuery`/`fetch_workspace`——前者已容忍、后者未消费，
   **跟版收益约等于零**；若按 git release 树跟版，则等于提前钉一个自标 v0.21.0 的中间态。
3. **二进制/传输面零漂移**（第 14/15/16/17 行）：relay 握手、0x31、diff LEB128、unix 帧、offer 与
   host-target 解析在两版间逐字节相同。P1 最怕的"套件没走的面偷偷变了"没有发生。

维护动作（给 P1 契约测试轮的 lead）：

- **维持 0.20.2 钉版**；在 `plan.md` §3.3 把"跟版与否待确认"改为本节结论，并加注上面第 2 条
  的归属混乱事实（npm tarball ≠ git release 树），免得后续轮次再按 HEAD 抄字段。
- **不要声明** `workspace_waiting_status`（第 4/11 行）；P5 做工作区列表 UI 时再连同
  `derived bucket` 一起打开，并以该 capability 有无在 Dart 侧做双路处理。
- 跟版触发点改为：daemon 发布真正的 0.21.0（waiting/toolPolicy/workspaceArchiveList 那批以
  `features` 键正式转正、`CLIENT_CAPS` 进 npm 包）时，再走一次本审计的复核并一次性跟版；
  不要在 0.20.x 的 patch 间反复横跳。
- P6 plugin 面开工前，单独重核 `plugin.set_required` 等 HEAD-only 符号在目标 daemon 版本上
  的在场性（以 `features.pluginRequired` 为 gate），不要直接抄当前 `ref/paseo` 工作树。
