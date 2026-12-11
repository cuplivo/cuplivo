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
