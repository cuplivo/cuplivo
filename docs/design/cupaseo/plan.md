# Cupaseo：把 Paseo 内嵌进 Cuplivo（计划文档）

> 状态：P0、P1、P2、P3 已完成，**待 P4**。P3 交付：只读工作台（目录/订阅/10 条目渲染/工具展示模型双适配器，见 `p3-workbench-design.md`）；ARB 新增 27 键（指纹 6420 全绿）。P2 交付：host 助手行 + 配对页 + 连接生命周期。P1 交付：协议层全套（真实 daemon 集成全绿 + 契约测试 + 0.20.2↔0.20.3 差异审计，见 `p1-protocol-notes.md` §11）。P0 交付：`p0-spike.md`（X25519/Noise）、`p0-daemon-integration.md`（真实 daemon CI 方案）、`p0-callsite-table.md`（47 处调用点分类）、`p0-kelivo-disposition.md`（Kelivo 处置结论）、§7 矩阵冻结、ADR `docs/adr/0023-paseo-client.md`。
> 分支：`feat/cupaseo`（基线 `142813f39`，Cuplivo 5.1.0+14）。
> 参照物：`ref/paseo`（Paseo 0.20.3 线，Apache-2.0；§3.3 钉死的连接代际仍为 0.20.2，跟版与否在 P1 契约测试时确认）。`ref/paseo/paseo-code-reuse.md` 是面向 DSH 插件的旧结论，本文只借其中"复用 daemon、不拆 provider 层"这一条。

## 0. 目标与非目标

**目标**：Cuplivo 成为 Paseo daemon 的原生 Flutter 客户端，在 Cuplivo 里复刻 Paseo App 的全部能力，用来远程驱动各家 coding agent（Claude Code / Codex / Copilot / OpenCode / Pi / OMP / ACP 系 / 插件 provider …）。

三条本地化约束（来自需求）：

1. **UI 复用优先**：先用 Cuplivo 现成组件（`lib/shared/widgets/`、`lib/shared/dialogs/`、`lib/desktop/widgets/`、markstream、terminal_view、`UnifiedDiffView`、文件预览等），没有再按 Cuplivo 风格新画。
2. **一个 host = 一个助手**：在"新建助手"菜单加入"各家 Coding agent"，走配对；host 的设置放在该助手的设置页里。
3. **直接复用 Paseo daemon**：不改 daemon、不 fork、不拆 provider 层；Cuplivo 只做客户端。

**非目标**：

- 不把 Paseo 的 RN/Expo UI 移植过来（栈不兼容，见 §3.2）。
- 不在 Cuplivo 里实现任何 agent 协议（ACP / Claude SDK / Codex app-server 等全由 daemon 吸收）。
- 不新增数据库表、列、索引（AGENTS.md：schema 归上游所有）。
- 不把 Paseo 的 timeline 镜像进 Cuplivo 的 `conversation_rows` / `message_rows`（见 §5.3）。
- 不做向后兼容层：只支持 §3.3 钉死的 daemon 代际，协议能力用 `server_info.features` 一次性 gate，不写 fallback。

## 1. 调研结论摘要

### 1.1 Paseo 的形态

- 客户端只和 daemon 说话；daemon 才和 agent 进程说话。Cuplivo 只需实现"daemon 的客户端"。
- 线协议：WebSocket，JSON 文本帧 + 二进制帧；`hello` → `server_info` 握手，`session` 信封，`requestId` 关联。入站 254 种、出站 281 种消息（`packages/protocol/src/messages.ts`）。
- 传输：直连 `ws(s)://host:port/ws`、unix socket / named pipe、SSH、**Relay + 端到端加密**（Noise_NK_25519_ChaChaPoly_SHA256，`protected` 模式为必选默认）。
- 配对：**没有 redeem RPC**。配对 offer 本身是信任锚：`https://app.paseo.sh/#offer=<base64url(JSON)>`，JSON 为 `{v:2, serverId, daemonPublicKeyB64, relay:{endpoint,useTls?}, minimumSecurityMode?}`；二维码就是这条 URL 字符串。
- 鉴权：`hello.auth` = 无 / `password` / `localCredential`（仅本机回环/unix/pipe，读 `$PASEO_HOME/local-credential`）。
- 时间线：`agent_stream`（实时，可能是增量）与 `fetch_agent_timeline_request`（权威、已投影）两条路径；epoch/seq 游标，`replacement`/`rewind` 事件；订阅为 owned subscription（服务端发 `subscriptionId`，重连后要重新登记）。
- 多 host：daemon 可经 `hosts.route.*` 路由到别的 daemon。**这与 Cuplivo 的"一个 host 一个助手"是两回事**，见 §6.4。

### 1.2 Cuplivo 已有的落脚点

| 需要 | 现成资产 | 缺口 |
| --- | --- | --- |
| "host = 助手" | `Assistant` 已有 `AssistantKind { local, deepSeekHarness }`，harness 助手是先例：存 `assistant_rows`、被 `chatAssistants` 排除、`HomePage._handleOpenOwner` 拦截、`HarnessSettingsPage` 先证明再保存、凭据不回填 | 新增一种 kind |
| "新建助手"菜单 | `showAdaptiveActionMenu` 三项（助手 / 群聊 / DeepSeek Harness），桌面 `assistants_pane.dart`、移动 `assistant_settings_page.dart` | 加第四项 |
| 扫码 / 二维码 | `QrScanPage`（mobile_scanner，仅 Android/iOS）、`PairingQrImage`、`tailcat_pairing_dialogs.dart` | 无缺口 |
| 对话渲染 | markstream、`ThinkingSheen`、`WorkspaceToolCardBody`、`UnifiedDiffView`、`showWorkspaceToolDetail`、`ToolPermissionRow`、`_AskUserInlineBody` | 多数卡片私有于 `chat_message_widget.dart` 或绑定 `ToolUIPart`，需抽出 |
| 终端 | vendored `terminal_view`（完整 xterm 仿真 + `TerminalView`），`TerminalTabStrip`、`TerminalKeyBar` | `TerminalSession` 绑定本地 `PtySession`，需换成远端字节流适配 |
| 文件 / 代码预览 | `CodeFilePreview`、`WorkspaceTextPreview`、`FileBrowser`、`SidePanelFilePreview` | `FileBrowser` 绑定本地文件系统，需抽象数据源 |
| 桌面侧栏 | `DesktopSidePanel` + `SidePanelTab` 体系（topics/files/web/preview） | 需新增 tab 种类 |
| 浏览器 | `BrowserService`、`BrowserPage` | 与 Paseo `browser.host.*`（daemon 反向驱动客户端浏览器）对接 |
| 语音 | `AsrProvider`（record / system / sherpa / cloud） | 可替代 Paseo daemon 侧 dictation |
| 通知 | `NotificationService`（本地通知，payload 路由） | 无 FCM/Expo 推送（见 §10 风险） |
| 隧道 | `libtailcat` + `HarnessTailcatTunnel`（环回 TCP 转发，支持 WS upgrade） | 可作为 daemon 的第三种直连通道 |
| 加密原语 | `pointycastle`（ChaCha20Poly1305、HMac、SHA256）、`crypto` | **X25519**（需 spike 确认，见 §4.2） |

### 1.3 本次调研的覆盖边界（如实说明）

- Paseo 协议、传输、E2EE、配对、时间线同步、数据联合类型、完整 RPC 目录：**已读源码并核对**（§4 引用）。
- Cuplivo 助手/Harness/存储/同步/备份契约、UI 组件库、聊天渲染、工作区/终端/浏览器/扫码能力：**已读源码并核对**。
- **Paseo App 的逐屏功能清单没有跑完**（两个调研子代理遇到配额限制中断）。§7 的对等矩阵是依据 `packages/app/src` 目录结构 + 协议 RPC 目录推出来的，**P0 必须用 `docs/` 与路由逐项核实后再冻结**，见 §11 的 P0-4。这是本计划里唯一尚未闭合的调研缺口。

## 2. 总体架构

```mermaid
flowchart LR
  subgraph Cuplivo["Cuplivo (Flutter)"]
    UI["lib/features/coding_agent/ (UI)"]
    PV["CodingAgentHostProvider (状态)"]
    CL["lib/core/services/paseo_client/ (纯 Dart 协议层)"]
    ASST["Assistant(kind=codingAgent) = host"]
    UI --> PV --> CL
    PV -. 读写 .-> ASST
  end
  CL -- "直连 ws / unix / tailcat 环回" --> D
  CL -- "Relay: Noise NK E2EE" --> R["Paseo relay (不可信)"] --> D
  D["Paseo daemon (不改动)"] --> A["Claude / Codex / Copilot / OpenCode / Pi / ACP ..."]
```

分层与边界（遵守"按独立变化原因划分"）：

| 层 | 位置 | 变化原因 | 依赖规则 |
| --- | --- | --- | --- |
| 协议层 | `lib/core/services/paseo_client/` | Paseo 协议演进 | **不得 import `package:flutter`**，可纯 Dart 单测；不认识 Cuplivo 任何类型 |
| 状态层 | `lib/core/providers/coding_agent_*_provider.dart` | host 生命周期、订阅聚合 | 依赖协议层 + `AssistantProvider`；不画 UI |
| 展示适配层 | `lib/features/coding_agent/presentation/` | `AgentTimelineItem` → 展示模型 | 纯函数，借鉴 protocol 的 `paseo-tool-presentation`；不依赖 widget |
| UI 层 | `lib/features/coding_agent/{pages,widgets}/` | 交互与视觉 | 只读状态层；桌面/移动各自布局，经 `ResponsiveHelper` 接线 |

协议层不放进 `dependencies/` 路径包：该目录的包有各自的 analyze/test 门禁，新增一个要改 CI；而 `lib/` 内的"禁止 import flutter"边界用一条 lint 测试（读目录下所有 import）即可钉住。

## 3. 关键决策与理由

### 3.1 用 Dart 重写客户端协议层，而不是嵌 Node

`@getpaseo/client` 是 TS，Cuplivo 是 Flutter 五端，iOS/Android 无法内嵌 Node。**复用的是 daemon 和协议契约，不是 TS 代码。** 代价是要自己维护协议的 Dart 实现，缓解措施：

- 只实现 §7 矩阵内的消息；未知消息/未知联合变体一律走"保真丢弃 + 计数"（类似现有 `UnknownPart`），不抛错、不崩 UI。
- 钉死 daemon 代际并用 `server_info.features` gate（§3.3）。
- 契约测试用 Paseo 自带夹具与真实 daemon 双重验证（§9）。

### 3.2 不移植 Paseo App UI

Expo + RN + Unistyles + Reanimated + 自研 markdown fork，与 Flutter 无任何可移植层。**只读它的行为（状态机、时间线同步策略、工具展示分段），不读它的视觉。** 可参考的纯逻辑：`packages/app/src/timeline/timeline-sync-plan.ts`、`turn-liveness.ts`、`packages/protocol/src/paseo-tool-presentation/`、`tool-call-display.ts`、`agent-state-bucket.ts`。

### 3.3 版本钉死

- 目标 daemon：**0.20.2**（`ref/paseo` 当前）。
- 连接后读 `server_info.version` 与 `features`；缺失必需 feature（§4.4 必需集合）时，host 状态为"需要升级 host"，给出一次性提示，**不做降级路径**（与 Paseo 自己的 feature contract 一致，也符合本仓库"不保留兼容层"规则）。
- 升级节奏：每次 Paseo 发新版，走一次"协议差异审计"（P8 之后的维护流程，见 §12）。**跟版决策（P1 契约轮，2026-12-11）**：维持 0.20.2 钉版——0.20.2→0.20.3 只有纯加法 optional 字段、二进制面零漂移（审计见 `p1-protocol-notes.md` §11），且 npm 的 `@getpaseo/protocol@0.20.3` tarball 与 git release 树归属不一致、跟版收益约零；触发点改为真 0.21.0 发布时一次性跟版。

### 3.4 timeline 不落 Cuplivo 数据库

daemon 的 `paseo.db`（SQLite WAL）才是权威。把它镜像进 `message_rows` 会：(a) 触发同步与备份，体积失控；(b) 与 daemon 的 epoch/rewind/replacement 语义冲突；(c) 需要新 `extensionKind` 并过 6 个注册表。因此：

- 内存里按 agent 维护"副本"（epoch/seq 游标 + 已投影条目），行为对齐 `docs/timeline-sync.md`。
- 可选的磁盘缓存属于**设备本地**文件（应用支持目录，类似 `FileHarnessTailcatIdentityStore`），不进数据库、不进备份、不同步；只用于冷启动秒开，随时可丢。第一版不做，列入 P7 优化。

### 3.5 host 存储：助手 payload 内的一个嵌套对象

沿用 harness 先例（`harnessUrl` 等字段在 `assistant_rows.payload` 里）。但 harness 是平铺字段，host 字段更多、且会演进，所以采用**一个嵌套值对象**：

```text
Assistant.kind = AssistantKind.codingAgentHost
Assistant.codingAgentHost = CodingAgentHost {
  serverId, daemonPublicKeyB64,            // 信任锚（relay / 指纹校验）
  transports: [relay{endpoint,useTls} | direct{url} | tailcat{address,port} | local{...}],
                                           // 密码不在这里：设备本地保存，见 D2
  minimumSecurityMode, pinnedSecurity,     // 一旦握过 protected，永久钉住
  lastSeenVersion?                          // 仅展示
}
```

要点：

- 与 harness 完全对称的守卫：`chatAssistants` 排除、`currentAssistant` 永不选中、`setCurrentAssistant`/`resolveConversationAssistant` 拒绝、`ChatOwnersProvider` 照常排序。**每个现有 `isDeepSeekHarness` 调用点都要逐个审视**，改为统一的 `isRemoteAgentHost`（harness ∪ codingAgentHost）或各自独立判断——这是 AGENTS.md "blast radius" 条款要求的：列出每个调用方并说明变化。P2 交付物里必须含这张调用点表。
- 凭据**绝不回填到输入框**，诊断日志走脱敏（对标 `redactHarnessTailcatAddresses`）。
- daemon 密码不进 payload，存设备本地密钥文件（D2）；payload 里只有一个 `passwordRequired` 布尔，供新设备判断要不要提示输入。
- 不新增 `BusinessEntityKind`、不新增 `extensionKind`、不新增 `BusinessKeyRegistry` 行（只用 `assistants_v1` 既有行）。每个 UI 偏好（如侧栏折叠、上次选中的工作区）**若要持久化**才需要新行，第一版一律内存态，P7 再决定。
- Kelivo 目标备份：助手的 `kind` 新值对 Kelivo 读者是未知字段，需要在 P2 验证 harness 的现有处置（`Assistant.fromJson` 容忍度、导出时是否剥离），**按 harness 的同一结论处理，并补一条 pin 测试**。不要自行发明第二套规则。

### 3.6 一个 host 一个助手；Paseo 内部的"多 host 路由"不暴露

`hosts.route.*` 是 daemon A 代理 daemon B。Cuplivo 用"每个 host 一个助手、各自直连"取代它——用户在 Cuplivo 里添加多个助手即得到多个 host，语义更直白。因此：

- **不实现** `hosts.route.*` / `hosts.link.*` / `hosts.add/update/remove`（daemon 内部的 connected-hosts 注册）。但 host 设置页要**只读展示**该 daemon 已登记的 connected hosts（若有），避免用户困惑；此项归 P6，标注"可选"。
- Paseo App 里的"host 切换器 / host 过滤器 / host picker"在 Cuplivo 里由**助手切换**天然承担，不单独画。

### 3.7 工作台入口形态（已定，见 D1）

harness 用整页路由（`HarnessWebPage`）。coding agent 的工作台信息量大得多（agent 列表 + 对话 + 终端 + 文件 + diff）。决策：

- **移动端**：点击该助手 → 推入 `CodingAgentWorkbenchPage`（全屏路由，返回键回到 Cuplivo 主页）。工作台内部自带"项目/工作区 → agent"导航与底部/顶部标签。
- **桌面端**：第一版同样用路由页，但页面内部用 `DesktopAdaptivePanes` 三栏（左：项目/工作区/agent；中：对话+标签；右：`DesktopSidePanel` 风格的文件/diff/终端）。P7 评估把它并入 `DesktopHomePage` 的 `IndexedStack` 作为一级 tab，以免与聊天侧栏割裂。
- 拦截点沿用 `HomePage._handleOpenOwner`（已有 harness 拦截，新增一个分支，复用"先收抽屉再推路由"的处理）。

这样不会把 agent 会话塞进 `currentConversation`，也就不会碰 `HomePageController`、`ChatFrostedBackdrop`、群聊逻辑。

## 4. 协议层（`lib/core/services/paseo_client/`）

### 4.1 模块切分

```text
paseo_client/
  transport/        PaseoTransport 接口 + direct_ws / unix_pipe / tailcat_loopback / relay_e2ee
  crypto/           noise_nk.dart, protected_records.dart (+ 夹具测试)
  frame/            frame_transport.dart (0x31), binary_demux.dart (0x01-0x42 全部 opcode)
  connection/       hello/auth/server_info, 心跳, 退避重连, owned_subscriptions
  rpc/              request/response 关联, 超时表, rpc_error
  models/           agent_types, timeline items(10), tool_call_detail(11), option_control(2), permission, attachment(7)
  sync/             timeline_replica (epoch/seq, catch-up, rewind, replacement), directory_sync (project/workspace/agent)
  api/              agents / workspaces / git / files / terminals / providers / daemon / schedules / plugins ...
```

传输接口只暴露"收发文本帧/二进制帧 + 关闭码"，E2EE 是一个**包装器**（装饰任意底层 WS），这样直连、tailcat 环回、relay 共用上层。

### 4.2 Relay E2EE 的 Dart 实现（P0 先做 spike，决定能不能走通）

规格（已从 `packages/relay/src` 核对，要点）：

- 协议名 `Noise_NK_25519_ChaChaPoly_SHA256`，prologue `utf8("paseo-relay-e2ee/1")`，预消息 `<- s`（daemon 静态公钥）。
- 握手：`-> e, es` 载荷 `[0x01,0x01]`，共 50 字节，放进文本帧 `{"type":"e2ee_hello","key":<另一把独立 X25519 公钥>,"capabilities":{"binaryCiphertext":true},"protected":{"v":1,"message":<b64>}}`；**每 1000ms 逐字节原样重发直到 `e2ee_ready`**；收到 `<- e, ee`（50 字节），校验 `selected`，split 得到 send/receive 两个 CipherState。
- 传输记录：每个应用帧 = 若干 Noise 分块，分块明文 `kind(1)||flags(1)||totalLength(u32 BE)||data`，线上为 `(len u16 BE || ciphertext)+`；`MAX_CHUNK_DATA_BYTES=65513`；nonce = `4字节0 || u64 LE 计数`，**不重钥、不回绕**；严格校验（先验 `protectedRecordByteLength(totalLength)==record长度` 再分配缓冲）。
- 降级防护：`minimumSecurityMode:"protected"` 或本地已钉住时，遇到 legacy `e2ee_ready` 立刻关 `4002` 且**不发送 hello 凭据**；`server_info.features.relayProtectedSecurity==true` 而当前握手是 legacy 也关 `4002`。`4002` 不重连。
- 只实现 `protected`，**不实现 legacy（NaCl box）**：当前 daemon 默认强制 protected。
- Relay 客户端 URL：`wss://<endpoint>/ws?serverId=<id>&role=client&v=2`；**不得**携带 `Authorization` / `paseo.bearer.*`。
- 最大帧：relay 32 MiB，直连 100 MiB。

**X25519 缺口**：`pointycastle 4.0` 带 ChaCha20Poly1305/HMac/SHA256，但我们没有确认它有 X25519。P0 spike 的验收：用 `ref/paseo/packages/relay/src/noise/fixtures/nk-25519-chachapoly-sha256.json` 的向量，纯 Dart 重放通过。选型顺序：(1) pointycastle 若自带 X25519 则零新增依赖；(2) 否则加 `cryptography`（纯 Dart、可选 native 加速），按 AGENTS.md 同一提交更新 `pubspec.lock`；(3) 不手写曲线运算。记入 ADR。

### 4.3 帧层

- `0x31` frame-transport：`[0x31][0x01][kind][flags START|END|ENCODED]`，deflate-raw（`dart:io` `ZLibCodec(raw: true)`）。**第一版不声明** `frame_codecs` 与 `binary_chunking_v1`（协议允许缺省；本机/大多数交互不需要），P5 做大文件/大 diff 时再打开，并过 100 MiB 解压上限守卫。
- 二进制 opcode 分域：终端 `0x01–0x08`、文件 `0x10–0x12`、plugin `0x20–0x22`、host route `0x30`（不实现）、diff `0x40–0x42`（含 LEB128 与 23 种高亮样式）。demux 必须对**未知 opcode 保真跳过**。

### 4.4 连接生命周期（直接照搬 Paseo 参数，常量集中一处）

`idle → connecting → connected(收到 server_info) → disconnected → disposed`；hello 超时 15 s；心跳 10 s/超时 15 s/连续 2 次失败重连；移动端回前台连续两个 5 s 窗口验证；退避 `min(1500·2ⁿ, 30000)`；`hello.rejected`、`4002`、`4401` 及旧式关闭原因**不重连**；`1013` 可重试。owned subscription 在断线后清空并按注册表**重新登记**；bootstrap 失败则丢弃 socket。

必需 feature 集合（P1 冻结，缺一则"需要升级 host"）：`ownedSubscriptions`、`timelineFreshnessCheck`、`wholeTurnTimeline`、`providerOptionControls`、`relayProtectedSecurity`（relay 路径）等；准确清单以读 `server_info.features` 的源码为准，写进 `server_requirements.dart` 并加测试断言。

客户端能力：沿用 Paseo 的 27 个 boolean capability，**只声明我们真正实现的**；未实现的不声明（daemon 会据此少发相应消息）。

## 5. 数据流与状态

### 5.1 状态层对象

- `CodingAgentHostProvider`：每个 codingAgentHost 助手一个连接（懒连接：仅在被打开/有关注订阅时建立；离开工作台且无待办关注时断开以省电，移动端尤其）。对外暴露 `HostPhase { unknown, connecting, connected, failed(reason), needsUpgrade, needsAuth }`——与 `HarnessConnectionProvider` 同形，使助手列表的在线点复用同一展示。
- `AgentDirectory`（每 host）：projects / workspaces / agents 三类目录的同步集合，基于 `sync:{generation,afterSeq}`。
- `AgentSession`（每 agent）：`TimelineReplica` + 流式状态 + 待处理权限 + 队列 + 选项控件值。
- 订阅管理：只在 UI 可见时 `agent.timeline.set_subscription`（带 cursors 做 freshness check），离开即释放。

### 5.2 时间线副本（对齐 `docs/timeline-sync.md`）

冷开 `tail` 取 40 条 projected + `wholeTurns`；有游标走 `after`；`reset:true` 原子替换并保留比 `endCursor` 新的实时行；`hasNewer` 循环追到头；向上翻页走 `before` 且只接受与 `startSeq` 相邻的页；`retirements` 先于 `entries` 应用；`agent.timeline.replacement` 触发整页重取；`agent.timeline.rewind` 退役区间。**这套状态机是纯逻辑，写成纯 Dart 并用 Paseo 同款场景表驱动测试。**

### 5.3 与 Cuplivo 既有聊天的关系

- 不使用 `Conversation`/`MessageRow`/`StreamingContentNotifier`/`ChatMessageWidget`。
- 展示层新建 `AgentTimelineView`，行类型 10 种（user / assistant / reasoning / tool_call / todo / error / notification / compaction / plugin / provider_switch）。
- 复用点（详见 §6.2）：markstream 渲染 assistant 文本、`ThinkingSheen`、工具卡外观、diff、权限行、AskUser 表单。

## 6. UI 与本地化

### 6.1 入口与配对（需求第 2 条）

**新建助手菜单**（移动 `assistant_settings_page.dart` `_showCreateMenu`、桌面 `assistants_pane.dart` `_AddOwnerButton`）新增第四项"各家 Coding agent"（图标用 `Lucide` 适配器里的现有字形，不用 `Icons.*`）。点击后：

1. 先 `addCodingAgentHostAssistant(name: 默认名)` 建空壳（对称 `addHarnessAssistant`），再推入 **`CodingAgentHostPairingPage`**（移动/桌面共用整页，与 harness 一致）。
2. 配对页方法选择器（沿用 `_HarnessMethodSelector` 的药丸分段样式，需要抽成共享控件，别复制）：
   - **扫码 / 粘贴配对链接**：`QrScanPage`（仅 Android/iOS）或粘贴 `https://app.paseo.sh/#offer=…`，解析为 relay 传输。
   - **直连地址**：`host:port` 或 `ws(s)://…` + 可选密码（局域网/Tailscale/VPN）。
   - **tailcat 地址**：复用现有 tailcat 身份与环回隧道，把 daemon 端口当作远端端口转发（可选，P2 后半）。
   - **本机 daemon（仅桌面）**：读 `$PASEO_HOME/paseo.pid` 的 `listen` 与 `local-credential`，一键连接；找不到则提示"本机未运行 Paseo"。P6 起，若 PATH 上有 `paseo` CLI，再给"启动本机 daemon"按钮（D3）。
3. **先证明再保存**（对标 harness）：真正完成 `hello`→`server_info` 才落库；失败按原因给文案（密码错误 / 协议不兼容 / 需升级 host / 无法到达 / relay 降级被拒）。保存时指纹与 `serverId` 一并写入并钉住 `protected`。
4. 名称默认取 `server_info.hostname`，用户可改。

SSH 传输：移动端无法 shell 出 `ssh`，桌面可 `Process.start('ssh', …)` 做 `-W` 转发。**第一版不做**，列入 P6（仅桌面）。

### 6.2 组件复用对照（需求第 1 条）

| Paseo 界面元素 | Cuplivo 复用 | 需要新做 / 抽取 |
| --- | --- | --- |
| 设置页卡片/行/开关/输入/分段 | `SectionCard`、`IosNavRow`、`IosSwitchRow`、`IosFormTextField`、`SegmentedTabs`、`IosSwitch` | — |
| 弹窗 / 表单 | `showAppDialog`、`showAdaptiveForm`、`showOptionSheet`、`showAdaptiveActionMenu`、`DesktopFormDialog` | — |
| Toast / 复制确认 | `showAppSnackBar`、`copyTextWithConfirmation` | — |
| assistant 文本 | `MarkdownWithCodeHighlight(streaming:)` | — |
| reasoning | `ThinkingSheen`、折叠/预览/展开三态（现为 `_ChainOfThoughtCard` 私有） | **抽出公共 `ReasoningBlock`** |
| 工具卡 | `WorkspaceToolCardBody` 外观、`WorkspaceFileChip`、`showWorkspaceToolDetail` | 现绑定 `ToolUIPart`：新增**展示模型 `ToolCardModel`** 作为两端共同输入（`ToolUIPart` 与 `ToolCallDetail` 各写一个适配器），再把卡片改为只吃 `ToolCardModel`——这是一次需要先设计后动手的重构，P3 内以最小面积完成 |
| diff | `UnifiedDiffView`（>500 行自动虚拟化） | 分栏/并排与逐行评论（Paseo review 功能）新做 |
| 权限请求 | `ToolPermissionRow` 样式、批准/拒绝 `IosIconButton` | 多选项 `actions[]`、`allow always`、plan/question/mode 四类请求的卡片新做 |
| 问答表单 | `_AskUserInlineBody` | 抽出为公共 `QuestionFormCard`，输入模型对齐 Paseo `question-form` |
| todo | 无 | 新做（轻量清单卡） |
| 子 agent | `SubagentTaskStrip`、`SubagentResultDivider` 样式 | 新做 provider subagent 树/详情（数据源不同） |
| 终端 | `terminal_view` 的 `Terminal`/`TerminalView`/`TerminalTheme`、`TerminalTabStrip`、`TerminalKeyBar`、`buildTerminalViewTheme` | `TerminalSession` 与本地 PTY 解耦：抽出 `TerminalByteStream` 接口，本地 PTY 与 Paseo 终端各一个实现；resize 采用"最后交互客户端获胜"策略 |
| 文件树 | `FileBrowser` | 抽出 `FileSystemSource`（本地实现 + Paseo `file_explorer`/`fs.*` 实现） |
| 代码/文本预览与编辑 | `CodeFilePreview`、`WorkspaceTextPreview`、`LongMessageEditor`（`re_editor`）、`PagedTextFileView` | 保存走 `fs.file.write`，冲突检测用 daemon 返回的 revision（对齐 `WorkspaceTextSnapshot` 思路） |
| 桌面侧栏容器 | `DesktopSidePanel` / `SidePanelTabBar` | 新增 tab 种类（agent 终端/diff/review），或工作台自带一套同款容器——倾向前者，改动面小 |
| 输入框 | `LongMessageEditor`、`MessageEditingController`、`ComposerAttachmentCard`、粘贴图片、拖拽 | **Composer 新做**（`ChatInputBar` 与 LLM 概念深度耦合，不改它）；弹层用 `DesktopGlassPopover` / `showOptionSheet` |
| 模型/模式/思考选择 | `showOptionSheet`、`ModelTagWrap`、`EffortSlider` | 由 daemon 的 `AgentOptionControl`（toggle/select）**数据驱动**渲染，不硬编码 mode/model |
| 上下文用量 | `ContextUsageRing`、`ContextUsageBreakdown` | 数据源换成 agent usage |
| 状态点/徽章 | `context.appColors.success/warning`、助手列表在线点 | 5 种 agent 状态桶 + attention 角标新做 |
| provider 图标 | `AssistantAvatar` 体系 | provider 图标资源需核对品牌/许可后入 `assets/icons/`（见 §10） |
| 语音输入 | `AsrProvider`（本机识别后把文字写入输入框） | 不走 daemon dictation；实时语音对话列入 P7 评估 |
| 通知 | `NotificationService`（新增 `agent-attention:` payload 前缀与路由） | — |
| 浏览器 | `BrowserService`、`SidePanelBrowser` | 实现 `browser.host.register` 与 `browser.automation.execute` 反向调用，映射到现有 19 个动作的子集 |

**风格铁律**（AGENTS.md）：图标只用 `Lucide`；桌面绝不出现 bottom sheet；新页面分桌面/移动布局并经 `ResponsiveHelper` 接线；动画用 `flutter_animate`/`animations`；所有文案进 ARB，四语言过 `tool/l10n/translate.py check`。

### 6.3 工作台信息架构

```text
工作台（host 助手的页面）
├─ 左/首屏：项目 → 工作区 → agent（状态点、attention 角标、置顶、归档组、未读）
├─ 中：agent 对话（时间线 + Composer + 队列条 + 权限/问答停靠区）
│   └─ 标签：多个 agent、终端、文件、diff/review 可并开（桌面）；移动端用顶部标签/切换面板
├─ 右（桌面）/ 抽屉（移动）：资源管理器（文件 / git / PR / worktrees / 脚本）
└─ 新建：新建工作区向导（项目选择 → 分支/worktree → provider/model/mode → 初始提示/附件/fork 上下文）
```

### 6.4 host 设置页（需求第 2 条后半：设置在助手设置里）

`CodingAgentHostSettingsPage`，由助手设置入口（移动 `AssistantEntryActions.openAssistantSettings`、桌面同函数）按 kind 分流，与 harness 同机制。分区（对应 Paseo `screens/settings/*` 与 `daemon.*` / `plugin.*` 等 RPC）：

1. **连接**：名称、传输与凭据（不回填）、指纹/`serverId`、安全模式（protected 已钉住提示）、重新配对、删除助手。
2. **Provider**：可用 provider 列表与安装/更新（`provider.installation.*`）、诊断（`provider_diagnostic`）、用量（`provider.usage.list`、`usage.list_reports`）、自定义 ACP/profile（读写 daemon config）。
3. **Daemon**：状态/版本/更新（`daemon.get_status`、`daemon.update`）、密码设置、配置重载、已连接客户端（`daemon.clients.list`）、权限与配对邀请（`daemon.get_pairing_offer`；注意二维码属于"能力凭据"，只在对话框中展示，不常驻、不写日志）。
4. **插件**：目录/注册表/安装/启停/日志/设置（`plugin.*`）。
5. **自动化**：schedules、loops、聊天室（`schedule/*`、`loop/*`、`chat/*`）。
6. **终端与编辑器**：终端 profile、打开位置（editor）。
7. **外观与行为**：host 级偏好（通知偏好、idle runtime 清理、重启恢复等 daemon config 项）。
8. **诊断**：日志导出、连接信息（脱敏）。

客户端本地偏好（字号、面板布局）归 Cuplivo 既有设置体系，不混进 host 设置。

## 7. 与 Paseo App 的功能对等矩阵（P0-4 已冻结）

核实基线：`ref/paseo` 0.20.3（`ref/paseo/packages/protocol/package.json` 的 `version`；与 §3.3 钉死的 0.20.2 差一个 patch，下文 RPC 名以 0.20.3 源码实测为准，是否跟版待 P1 确认）。核实方法：以 `ref/paseo/packages/protocol/src/messages.ts` 及同目录各 RPC schema 文件的 `z.literal("*.request")` 为准提取确切 RPC 名（dotted 新名与 flat 旧名双轨并存，见 `ref/paseo/docs/rpc-namespacing.md`），再以 `ref/paseo/packages/app/src/app/` 路由与 `ref/paseo/docs/` 逐项对屏。未标「P0-4 待补核」的行均已核到下列路径；标了待补核的只剩语义细节，不影响状态与分期。

状态图例：◻ 待做　▲ 需要新协议/新抽取（含插件贡献点的归类难点，见备注）　— 不做（附理由）。分期见 §11。插件贡献点归类原则（§13 D5）：贡献对象只有纯数据字段（标题/图标/颜色/参数 schema 等）为**声明式**；含 `Component`、`run`、`onSubmit`、`onSelect`、`transform` 等函数字段、必须在插件 client bundle 里执行 JS/React 者为**执行式**。依据文件：`ref/paseo/packages/plugin/src/client/contracts.ts`（`PluginClientContext` 全量注册方法）。

| 域 | 功能 | 状态 | 分期 | Paseo 依据 | 备注 |
| --- | --- | --- | --- | --- | --- |
| 连接 | 直连 `ws(s)://host:port/ws`、unix socket / named pipe | ◻ | P1 | `ref/paseo/packages/protocol/src/host-target.ts`、`ref/paseo/packages/protocol/src/daemon-endpoints.ts`、`ref/paseo/docs/architecture.md` | tailcat 环回为 Cuplivo 本地通道（§6.1），无 Paseo RPC |
| 连接 | Relay E2EE（`protected` 模式 Noise_NK） | ▲ | P1（P0 spike 先行） | `ref/paseo/docs/relay-endpoint-security.md`、`ref/paseo/packages/relay/src/` | 需新抽取 X25519 实现，见 §4.2；legacy 模式不实现 |
| 连接 | SSH 转发（仅桌面） | ◻ | P6 | `ref/paseo/packages/protocol/src/ssh-transport.ts` | 移动端做不了 shell 出 `ssh`，§6.1 已定第一版不做 |
| 配对 | 扫码、粘贴配对链接、手动直连、本机自动发现 | ◻ | P2 | `ref/paseo/packages/protocol/src/connection-offer.ts`、`ref/paseo/packages/protocol/src/connection-offer-wire.ts`、`ref/paseo/packages/app/src/app/settings/hosts/index.tsx`、`ref/paseo/packages/app/src/app/welcome.tsx` | offer JSON v2 本身即信任锚，无 redeem RPC（§1.1） |
| 鉴权 | `hello.auth` 无密码 / `password` / `localCredential`、连接节流退避 | ◻ | P1–P2 | `ref/paseo/packages/protocol/src/messages.ts`（`hello`/`server_info`/`hello.rejected`）、`ref/paseo/docs/permissions.md`、`ref/paseo/docs/protocol-compatibility.md` | 密码设置走 `daemon.auth.password.set.request`（见 Daemon 管理行） |
| agent 目录 | 列表、状态桶、排序/分组、置顶、重命名（含标签）、归档/取消归档、删除、未读/attention 角标 | ◻ | P3–P4 | `ref/paseo/packages/protocol/src/messages.ts`（`fetch_agents_request`、`archive_agent_request`、`close_items_request`、`delete_agent_request`、`clear_agent_attention_response`）、`ref/paseo/packages/protocol/src/agent-state-bucket.ts`、`ref/paseo/packages/protocol/src/agent-labels.ts`、`ref/paseo/packages/app/src/archived-agents/` | `agent.metadata.update.request` 承担重命名/标签类更新 |
| agent 创建 | provider/model/mode/思考、工作区/worktree/分支、初始提示、附件、fork 上下文、幂等 | ◻ | P4 | `ref/paseo/packages/protocol/src/messages.ts`（`agent.create.request`、`creation.subscribe.request`、`create_agent_request`、`import_agent_request`、`fetch_recent_provider_sessions_request`）、`ref/paseo/packages/app/src/screens/new-workspace-screen.tsx`、`ref/paseo/packages/app/src/app/new.tsx`、`ref/paseo/docs/rpc-namespacing.md` | dotted 与 flat 两套创建 RPC 并存（compat 双轨），实现选 dotted |
| agent 会话 | 实时流、权威分页补齐、timeline 内搜索、跳到提示、重连恢复 | ◻ | P3 | `ref/paseo/packages/protocol/src/messages.ts`（`agent.timeline.set_subscription.request`、`fetch_agent_timeline_request`、`agent.timeline.search.request`、`agent.timeline.list_prompts.request`、`agent.timeline.append.request`、`session.events.set_subscription.request`）、`ref/paseo/docs/timeline-sync.md`、`ref/paseo/packages/app/src/agent-stream/chat-find/`、`ref/paseo/packages/app/src/pane-find/` | owned subscription 重连后重新登记（§4.4） |
| 时间线渲染 | 10 种条目 | ◻ | P3 | `ref/paseo/packages/protocol/src/agent-types.ts`（`AgentTimelineItem`：`user_message`、`assistant_message`、`reasoning`、`tool_call`、`todo`、`error`、`notification`、`compaction`、`plugin`、`provider_switch`） | `tool_call` 另有 running/completed/failed/canceled 四态 |
| 时间线渲染 | 11 种工具详情 | ◻ | P3 | `ref/paseo/packages/protocol/src/agent-types.ts`（`ToolCallDetail`：`shell`、`read`、`edit`、`write`、`search`、`fetch`、`worktree_setup`、`sub_agent`、`plain_text`、`plan`、`unknown`）、`ref/paseo/packages/protocol/src/paseo-tool-presentation/` | |
| 交互 | 发送、打断/steer/排队、队列提升/撤回、取消 | ◻ | P4 | `ref/paseo/packages/protocol/src/messages.ts`（`send_agent_message_request`、`cancel_agent_request`、`agent.queue.promote.request`、`agent.queue.withdraw.request`，`ActiveTurnBehavior`=`interrupt`/`steer`/`queue`）、`ref/paseo/packages/app/src/agent-queue/index.ts` | |
| 权限 | 工具/计划/提问/模式请求（另有 `other` 兜底类）、选项动作、允许一次/总是 | ◻ | P4 | `ref/paseo/packages/protocol/src/messages.ts`（`agent_permission_request`/`agent_permission_response`）、`ref/paseo/packages/protocol/src/agent-types.ts`（`AgentPermissionRequestKind`=`tool`\|`plan`\|`question`\|`mode`\|`other`）、`ref/paseo/docs/permissions.md` | 原稿「四类」更正为四类主类 + `other` |
| 选项 | mode/model/thinking/feature 与 provider 自定义控件 | ◻ | P4 | `ref/paseo/packages/protocol/src/messages.ts`（`provider.controls.list.request`、`agent.config.apply.request`、`set_agent_mode_request`、`set_agent_model_request`、`set_agent_thinking_request`、`set_agent_feature_request`）、`ref/paseo/packages/protocol/src/option-controls.ts`、`ref/paseo/packages/app/src/agent-controls/` | 数据驱动渲染（toggle/select），不硬编码（§6.2） |
| 命令 | daemon 斜杠命令发现与补全 | ◻ | P4 | `ref/paseo/packages/protocol/src/messages.ts`（`list_commands_request`）、`ref/paseo/packages/app/src/agent-commands/` | 与客户端斜杠命令（下行）是两回事 |
| 命令 | 客户端斜杠命令（app 本地执行，不经 daemon 命令表） | ◻ | P4 | `ref/paseo/packages/app/src/client-slash-commands/index.ts`、`ref/paseo/packages/app/src/composer/` | 新增行：原稿只列了 daemon 命令发现；插件的 `addSlashCommand` 归插件行 |
| 提及/附件 | `@` 文件补全；7 种附件 + 图片内容块 | ◻ | P4–P5 | `ref/paseo/packages/protocol/src/messages.ts`（`AgentAttachmentSchema` discriminatedUnion 7 种：forge change request、forge issue、github PR、github issue、text、review、uploaded file；`directory_suggestions_request`）、`ref/paseo/packages/protocol/src/agent-types.ts`（图片以 `{type:"image"}` 内容块发送）、`ref/paseo/packages/app/src/attachments/` | 「图片/文件」在协议里分属内容块与 uploaded-file 附件，原稿表述已按此更正 |
| 回溯 | rewind、fork、reload、provider switch | ◻ | P4 | `ref/paseo/packages/protocol/src/messages.ts`（`agent.rewind.request`、`agent.fork_context.request`、`agent.provider.switch.request`、`agent.detach.request`、`refresh_agent_request`） | `refresh_agent_request` 是否即 UI 的 reload，P0-4 待补核（P1 契约测试时确认） |
| 子 agent / 后台任务 | provider subagents 列表与时间线、background work 列表与停止 | ◻ | P5 | `ref/paseo/packages/protocol/src/messages.ts`（`agent.provider_subagents.list.request`、`agent.provider_subagents.timeline.get.request`、`agent.background_work.list.request`、`agent.background_work.stop.request`）、`ref/paseo/packages/protocol/src/client-capabilities.ts`（`provider_subagents`、`background_agents`）、`ref/paseo/packages/app/src/subagents/`、`ref/paseo/packages/app/src/background-work/` | |
| 工作区 | 项目增删改、图标、建议、clone、项目配置读写 | ◻ | P5 | `ref/paseo/packages/protocol/src/messages.ts`（`project.add.request`、`project.list.request`、`project.rename.request`、`project.remove.request`、`project.icon.get.request`、`project.icon.set.request`、`project.suggestions.request`、`project.create_directory.request`、`project.github.clone.request`、`read_project_config_request`、`write_project_config_request`）、`ref/paseo/packages/app/src/add-project-flow/`、`ref/paseo/packages/app/src/screens/projects-screen.tsx`、`ref/paseo/packages/app/src/app/open-project.tsx` | 部分原属「新建工作区向导」前置步骤，单列如下 |
| 工作区 | 创建/归档/恢复（含 recovery 检查与还原）、标题、固定、标签、基线分支、未读、清除 attention | ◻ | P5 | `ref/paseo/packages/protocol/src/messages.ts`（`workspace.create.request`、`workspace.archive.list.request`、`workspace.archive.undo.request`、`workspace.metadata.update.request`、`workspace.title.set.request`、`workspace.pin.set.request`、`workspace.label.list/update/delete/assignment.set.request`、`workspace.base_branch.set.request`、`workspace.mark_unread.request`、`workspace.clear_attention.request`、`workspace.recovery.inspect.request`、`workspace.recovery.restore.request`、`fetch_workspace_request`、`fetch_workspaces_request`）、`ref/paseo/packages/app/src/app/h/[serverId]/workspace/[workspaceId]/index.tsx`、`ref/paseo/packages/app/src/workspace-recovery/`、`ref/paseo/packages/app/src/archived-workspaces/` | |
| 工作区 | 脚本列表/启停、setup 运行与订阅 | ◻ | P5 | `ref/paseo/packages/protocol/src/messages.ts`（`workspace.script.list.request`、`workspace.script.start.request`、`workspace.script.stop.request`、`workspace.setup.run.request`、`workspace.setup.subscribe.request`、`start_workspace_script_request`、`workspace_setup_status_request`）、`ref/paseo/packages/app/src/screens/workspace/scripts/` | |
| 工作区 | 新建工作区向导（项目→分支/worktree→provider/model/mode→初始提示/附件/fork 上下文） | ◻ | P5 | `ref/paseo/packages/app/src/screens/new-workspace-screen.tsx`、`ref/paseo/packages/app/src/screens/new-workspace-picker-state.ts`、`ref/paseo/packages/app/src/screens/new-workspace-fork-context.ts`、`ref/paseo/packages/app/src/new-workspace-launch/`、`ref/paseo/packages/protocol/src/messages.ts`（`workspace.create.request`） | 新增行：原稿混在「agent 创建」与「工作区」两行之间，向导本身单列 |
| 文件 | 目录浏览、搜索建议、查看、编辑保存、新建/重命名/复制/删除、上传下载（二进制 0x10–0x12）、订阅变更 | ◻ | P5 | `ref/paseo/packages/protocol/src/messages.ts`（`file_explorer_request`、`directory_suggestions_request`、`fs.entry.create.request`、`fs.entry.delete.request`、`fs.entry.duplicate.request`、`fs.entry.rename.request`、`fs.file.write.request`、`fs.file.subscribe.request`、`fs.file.unsubscribe.request`、`file.upload.request`、`file_download_token_request`）、`ref/paseo/packages/protocol/src/binary-frames/file-transfer-wire.ts`、`ref/paseo/packages/app/src/file-explorer/`、`ref/paseo/packages/app/src/file-pane/`、`ref/paseo/packages/app/src/file-panels/` | |
| Git | 状态、diff 流、提交、推送/拉取/合并、切分支、stash、worktree、丢弃更改、提交历史/单文件 diff、分支校验与建议 | ◻ | P5 | `ref/paseo/packages/protocol/src/messages.ts`（`checkout_status_request`、`checkout_commit_request`、`checkout_push_request`、`checkout_pull_request`、`checkout_merge_request`、`checkout_merge_from_base_request`、`checkout_switch_branch_request`、`checkout.refresh.request`、`checkout.rename_branch.request`、`checkout.discard_changes.request`、`checkout.worktrees.list.request`、`checkout.commits.list.request`、`checkout.commits.file_diff.request`、`checkout.diff.get.request`、`stash_list_request`、`stash_save_request`、`stash_pop_request`、`validate_branch_request`、`branch_suggestions_request`、`paseo_worktree_list_request`、`paseo_worktree_archive_request`、`create_paseo_worktree_request`、`subscribe_checkout_diff_request`、`diff.subscribe.request`）、`ref/paseo/packages/protocol/src/binary-frames/diff.ts`（0x40–0x42）、`ref/paseo/packages/app/src/git/` | flat/dotted 双轨并存同上 |
| Forge | PR 创建/状态/合并、auto-merge、检查详情、PR 时间线、issue/PR/仓库搜索 | ◻ | P5 | `ref/paseo/packages/protocol/src/messages.ts`（`checkout_pr_create_request`、`checkout_pr_status_request`、`checkout_pr_merge_request`、`checkout.forge.set_auto_merge.request`、`checkout.forge.get_check_details.request`、`checkout_pull_request`、`pull_request_timeline_request`、`forge.search.request`、`github_search_request`、`workspace.github.search_repositories.request`）、`ref/paseo/packages/protocol/src/forge-manifest.ts`、`ref/paseo/docs/forge-providers.md`、`ref/paseo/docs/rpc-namespacing.md`（Forge Namespacing 节） | `checkout.github.set_auto_merge.request`/`checkout.github.get_check_details.request` 为既存 compat 名，迁移目标为 `checkout.forge.*` |
| Review | diff 逐行评论并作为 review 附件发给 agent | ◻ | P5 | `ref/paseo/packages/app/src/review/`（`comment-sheet.tsx`、`surface.tsx`、`store.ts`）、`ref/paseo/packages/protocol/src/messages.ts`（`AgentAttachmentSchema` 的 review 变体） | 更正原稿：协议层无独立 `review.*` RPC，评论状态在 app 侧、发送靠附件 |
| 终端 | 多终端创建/重命名/杀死/捕获、回放、resize、活动状态、profile、移动端扩展键 | ◻ | P5 | `ref/paseo/packages/protocol/src/messages.ts`（`create_terminal_request`、`kill_terminal_request`、`capture_terminal_request`、`subscribe_terminal_request`、`subscribe_terminals_request`、`list_terminals_request`、`terminal.rename.request`）、`ref/paseo/packages/protocol/src/binary-frames/terminal-wire.ts`（0x01–0x08）、`ref/paseo/packages/protocol/src/terminal-stream-protocol.ts`、`ref/paseo/packages/protocol/src/terminal-activity.ts`、`ref/paseo/packages/protocol/src/terminal-profiles.ts`、`ref/paseo/packages/app/src/terminal/`、`ref/paseo/docs/terminal-activity.md`、`ref/paseo/docs/terminal-rendering.md` | resize「最后交互客户端获胜」为 app 行为，见 §6.2 |
| 浏览器 | daemon 反向驱动客户端浏览器（注册 + 19 个自动化动作） | ◻ | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`browser.host.register.request`）、`ref/paseo/packages/protocol/src/browser-automation/rpc-schemas.ts`（`browser.automation.execute.request` 及 `list_tabs`/`new_tab`/`snapshot`/`click`/`fill`/`wait`/`type`/`keypress`/`navigate`/`back`/`forward`/`reload`/`screenshot`/`upload`/`select`/`hover`/`drag`/`logs`/`evaluate`/`scroll`/`resize`/`close_tab`）、`ref/paseo/packages/protocol/src/browser-automation/capabilities.ts`、`ref/paseo/packages/app/src/desktop/browser/pane/` | 桌面 Linux 无内嵌 WebView 时降级系统浏览器（§10） |
| Provider 管理 | 列表/模型/模式/feature、快照刷新、安装与更新、诊断、用量 | ◻ | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`list_available_providers_request`、`list_available_provider_models_request`、`list_available_provider_modes_request`、`list_provider_features_request`、`get_providers_snapshot_request`、`refresh_providers_snapshot_request`、`provider.installation.inspect.request`、`provider.installation.check_updates.request`、`provider.installation.update.request`、`provider.installation.update.subscribe.request`、`provider_diagnostic_request`、`provider.usage.list.request`、`usage.list_reports.request`）、`ref/paseo/docs/providers.md`、`ref/paseo/packages/app/src/app/settings/hosts/[serverId]/providers/[providerId].tsx`、`ref/paseo/packages/app/src/provider-settings/`、`ref/paseo/packages/app/src/provider-selection/` | 安装/更新的状态与进度走 `provider.installation.report`/`cancel`（server 侧子进程通道，客户端只消费镜像请求） |
| Provider 管理 | 自定义 provider / ACP profile、agent profiles、agent skills | ◻ | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`agent.skills.get_status.request`、`agent.skills.save_selection.request`、`agent.skills.reconcile.request`、`agent.skills.uninstall.request`、`agent.skills.import_legacy_selection.request`）、`ref/paseo/packages/protocol/src/agent-profile.ts`、`ref/paseo/packages/protocol/src/provider-config.ts`、`ref/paseo/packages/app/src/agent-profiles/`、`ref/paseo/packages/app/src/agent-skills/`、`ref/paseo/docs/custom-providers.md` | 新增行：原稿「自定义 ACP/profile」只在 §6.4 设置分区出现，矩阵补行（profiles/skills 含 app 侧本地状态，写路径以 daemon config 为准，P0-4 待补核） |
| Daemon 管理 | 状态/更新/密码设置/配置读写与重载/Tailscale 设置、已连接客户端列表、配对邀请、本机启停（CLI，非 RPC） | ◻ | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`daemon.get_status.request`、`daemon.update.request`、`daemon.auth.password.set.request`、`daemon.config.reload.request`、`daemon.get_pairing_offer.request`、`daemon.tailscale.set.request`、`get_daemon_config_request`、`set_daemon_config_request`、`restart_server_request`、`shutdown_server_request`）、`ref/paseo/packages/protocol/src/daemon-clients.ts`（`daemon.clients.list.request`、`daemon.clients.changed`）、`ref/paseo/packages/app/src/devices/`（`connected-devices-view.tsx`、`daemon-password-sheet.tsx`）、`ref/paseo/packages/app/src/screens/settings/daemon-lifecycle.ts` | 本机 daemon 启停按 D3 走 `paseo` CLI 二次确认，不发 RPC；配对二维码只在对话框展示（§6.4） |
| Daemon 管理 | 诊断（日志导出、连接信息脱敏） | ◻ | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`diagnostics.request`）、`ref/paseo/packages/app/src/diagnostics/` | 新增行：对应 §6.4 诊断分区，原稿未单列 |
| 编辑器 | 可用编辑器列表、在编辑器中打开 | ◻ | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`list_available_editors_request`、`open_in_editor_request`）、`ref/paseo/packages/app/src/screens/settings/editor-section.tsx`、`ref/paseo/packages/app/src/screens/settings/open-location/` | 新增行：原稿遗漏，§6.4「打开位置（editor）」对应此项 |
| 插件 | 管理面：目录/注册表/安装（目录源与来源更新）/启停/重载/删除/required/日志/设置、RPC 调用与订阅、二进制 payload、通知推送 | ◻ | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`plugin.list.request`、`plugin.catalog.get.request`、`plugin.registry.list.request`、`plugin.registry.get.request`、`plugin.directory.inspect.request`、`plugin.directory.install.request`、`plugin.source.install.request`、`plugin.source.status.request`、`plugin.source.update.request`、`plugin.source.update.preview.request`、`plugin.source.update.apply.request`、`plugin.enable.request`、`plugin.disable.request`、`plugin.reload.request`、`plugin.remove.request`、`plugin.set_required.request`、`plugin.logs.get.request`、`plugin.rpc.invoke.request`、`plugin.rpc.subscribe.request`）、`ref/paseo/packages/protocol/src/binary-frames/plugin.ts`（0x20–0x22，保留 0x20–0x2f）、`ref/paseo/packages/protocol/src/plugin-registry.ts`、`ref/paseo/packages/protocol/src/plugin-requirements.ts`、`ref/paseo/packages/protocol/src/plugin-overview.ts`、`ref/paseo/docs/plugins.md`、`ref/paseo/packages/app/src/app/settings/hosts/[serverId]/plugins/[pluginId]/index.tsx`、`ref/paseo/packages/app/src/app/settings/hosts/[serverId]/plugin-directory/[owner]/[slug].tsx` | 设置读写经 `plugin.rpc.*` + settings schema（`ref/paseo/packages/plugin/src/settings.ts`），非独立 settings RPC |
| 插件 | 插件注册 provider / usage source（服务端贡献，客户端只消费快照与安装状态） | ◻ | P6 | `ref/paseo/docs/plugins.md`（Contribute a provider、Usage sources 节）、`ref/paseo/packages/protocol/src/provider-snapshot-codec.ts`、`ref/paseo/packages/protocol/src/messages.ts`（`provider.installation.*` 桥） | 新增行：provider 的执行在 daemon 子进程，Cuplivo 无额外实现，只保证快照/诊断/用量/安装状态渲染一致 |
| 插件贡献点 | 附件来源 `addAttachmentSource`、主题 `addTheme`：纯数据（标题/图标/搜索 RPC 契约、颜色表），无组件字段 | ▲ 声明式 | P6 | `ref/paseo/packages/plugin/src/contracts.ts`（`PluginAttachmentSourceContribution`、`PluginThemeContribution`）、`ref/paseo/packages/app/src/plugins/attachments/` | 附件搜索经 `plugin.rpc.invoke.request`；主题色映射到 Cuplivo 时只取色值不取字体/布局 |
| 插件贡献点 | 头部按钮 `addHeaderButton`、composer pill `addComposerPill`：呈现为数据（title/icon/label/visible/disabled、menu 条目），行为含 `onPress` 回调与 popover `Content` 组件 | ▲ 呈现声明式、行为执行式 | P6 | `ref/paseo/packages/plugin/src/client/buttons.ts`（`PluginButton`、`PluginButtonBehavior`）、`ref/paseo/packages/plugin/src/client/contracts.ts` | 按钮与菜单可按数据渲染；点击行为是插件 JS，Flutter 无法原样执行，只能在插件提供对应 RPC/action 时转译（逐插件，P0-4 待补核），popover 组件不做、显示说明行 |
| 插件贡献点 | 动作 `addAction`、快捷键 `addKeybinding`、命令面板条目 `addCommandCenterItem`、客户端斜杠命令 `addSlashCommand`：注册数据声明式，`run`/`onSelect`/`onSubmit` 回调执行式；仅 `addKeybinding` 纯数据 | ▲ 注册声明式、回调执行式 | P6（快捷键 P7） | `ref/paseo/packages/plugin/src/client/contracts.ts`、`ref/paseo/packages/plugin/src/client/actions.ts`（`PluginActionContribution`、`PluginKeybindingContribution`）、`ref/paseo/packages/app/src/plugins/actions.ts`、`ref/paseo/packages/app/src/plugins/shortcuts/`、`ref/paseo/docs/keyboard-shortcuts.md`（Plugin actions 节） | 与行「命令面板/快捷键」的宿主 registry 同表管理；回调无 RPC 对应时条目显示但不可用，不静默吞 |
| 插件贡献点 | 屏幕/设置屏/侧栏项与视图/composer pill 项/composer 项/聊天页脚项/新建工作区项/工作区行徽章：均以 React `Component` 注册 | — | — | `ref/paseo/packages/plugin/src/client/contracts.ts`（`addScreen`/`addSurface`、`addSettingsScreen`、`addSidebarView`、`addSidebarHeaderItem`、`addSidebarFooterItem`、`addSidebarItem`、`addComposerPillItem`、`addComposerItem`、`addChatFooterItem`、`addNewWorkspaceItem`、`addWorkspaceRowBadgeItem`，贡献对象均带 `Component: ComponentType<…>`）、`ref/paseo/packages/plugin/src/client/composer.tsx`、`ref/paseo/packages/plugin/src/client/new-workspace.tsx`、`ref/paseo/packages/app/src/plugins/surface-screen.tsx`、`ref/paseo/packages/app/src/app/h/[serverId]/plugin/[pluginId]/[contributionKind]/[contributionId].tsx` | 执行式：Flutter 无法执行 React 组件（D5），对应位置放说明行 |
| 插件贡献点 | 工作区/agent/文件面板：`params` schema 与 `identity` 为数据，面板体为 React `Component` | — | — | `ref/paseo/packages/plugin/src/client/contracts.ts`（`addWorkspacePanel`、`addAgentPanel`、`addFilePanel`）、`ref/paseo/packages/app/src/plugins/workspace-panels/`、`ref/paseo/packages/app/src/plugins/workspace-layout/`、`ref/paseo/docs/plugins.md`（Workspace panels 段） | 执行式（D5）；tab 目标落到 Cuplivo 工作区时渲染「需在 Paseo App 查看」占位，不影响 params 数据的协议解析 |
| 插件贡献点 | 时间线 renderer 与 transformer：renderer 为 React `Component`，transformer 为 `transform()` 回调 | —（通用卡片替代） | 通用卡片 P3，renderer/transformer 不做 | `ref/paseo/packages/plugin/src/client/contracts.ts`（`addTimelineRenderer`、`addTimelineTransformer`）、`ref/paseo/packages/protocol/src/agent-types.ts`（`PluginTimelineItem`：`kind`/`version`/`data`）、`ref/paseo/packages/protocol/src/client-capabilities.ts`（`plugin_timeline_items`） | 执行式（D5）；`plugin` 条目走通用卡片显示 kind 与可折叠 data JSON（§13 D5） |
| 插件贡献点 | 通知 `plugin.notification`：推送为协议数据，点击回调 `onNotificationOpen` 为执行式 | ◻（推送与点击路由按本地通知实现） | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`plugin.notification`）、`ref/paseo/packages/plugin/src/client/notifications.ts`、`ref/paseo/docs/plugins.md`（Send notifications 节）、`ref/paseo/packages/app/src/plugins/notification-open.ts`、`ref/paseo/packages/protocol/src/client-capabilities.ts`（`plugin_notifications` feature gate） | 插件自定义 handler 不执行；点击按 `open` 数据（agent/screen id）路由，screen 类走说明行 |
| 插件贡献点 | client bundle 分发与缓存（按 host 缓存 bundle、SHA-256 校验） | — | — | `ref/paseo/packages/app/src/plugins/client-bundles/`、`ref/paseo/packages/app/src/plugins/registry.ts`、`ref/paseo/docs/plugins.md`（client bundles 段） | Flutter 不下载、不执行 bundle；插件目录与管理面仍完整支持（上一行） |
| 自动化 | schedules（create/list/inspect/logs/pause/resume/delete/run-once/update） | ◻ | P6 | `ref/paseo/packages/protocol/src/schedule/rpc-schemas.ts`、`ref/paseo/packages/protocol/src/schedule/types.ts`、`ref/paseo/packages/app/src/app/schedules.tsx`、`ref/paseo/packages/app/src/screens/schedules-screen.tsx`、`ref/paseo/packages/app/src/schedules/`、`ref/paseo/docs/forms.md` | RPC 用斜杠名（`schedule/create` 等），非 dotted，为协议内既存形状 |
| 自动化 | loops（run/list/inspect/logs/stop） | ◻ | P6 | `ref/paseo/packages/protocol/src/loop/rpc-schemas.ts` | 同上，斜杠名 RPC |
| 自动化 | 聊天室（create/list/inspect/delete/post/read/wait） | ◻ | P6 | `ref/paseo/packages/protocol/src/chat/rpc-schemas.ts`、`ref/paseo/packages/protocol/src/chat/types.ts`、`ref/paseo/packages/app/src/chat-rail/` | 同上，斜杠名 RPC |
| 隧道 | 端口暴露：tunnel providers/exposures 列表、exposure 开/关、变更推送；工作区脚本 tunnel 开/关 | ◻（评估） | P6 | `ref/paseo/packages/protocol/src/tunnels.ts`（`tunnel.providers.list.request`、`tunnel.exposures.list.request`、`tunnel.exposure.open.request`、`tunnel.exposure.close.request`、`tunnel.exposure.changed`）、`ref/paseo/packages/protocol/src/messages.ts`（`workspace.script.tunnel.open.request`、`workspace.script.tunnel.close.request`）、`ref/paseo/docs/plugins.md`（内置 `cloudflared-tunnel`/`tailscale-funnel` tunnel providers） | 移动端价值有限，P6 先落列表/开关 UI，传输复用 daemon 侧 provider |
| 隧道 | network tunnel 票据 | ◻（评估） | P6 | `ref/paseo/packages/protocol/src/messages.ts`（`network.tunnel.create_ticket.request`）、`ref/paseo/packages/protocol/src/network-tunnel/index.ts`、`ref/paseo/packages/protocol/src/network-tunnel/codec.test.ts` | 原稿「0x… 16 字节头」未在 codec 中核到该数字，已删；线格式以 `network-tunnel/` 为准（P0-4 待补核：票据流程细节） |
| 语音 | daemon 听写（stream start/chunk/finish/cancel） | —（Cuplivo ASR 替代） | P4（ASR） | `ref/paseo/packages/protocol/src/messages.ts`（`dictation_stream_start`/`chunk`/`finish`/`cancel`、`dictation_stream_ack`/`partial`/`final`/`error`）、`ref/paseo/packages/app/src/dictation/` | 不走 daemon 听写；本机识别后写输入框（§6.2） |
| 语音 | 实时语音模式 | ◻（评估） | P7 | `ref/paseo/packages/protocol/src/messages.ts`（`voice_audio_chunk`、`set_voice_mode`、`voice_input_state`）、`ref/paseo/packages/protocol/src/speech/`、`ref/paseo/packages/app/src/voice/`、`ref/paseo/packages/app/src/audio/` | |
| 通知 | attention 本地通知与点击路由 | ◻ | P4 | `ref/paseo/packages/protocol/src/messages.ts`（`agent_attention_required`）、`ref/paseo/packages/protocol/src/agent-attention-notification.ts`、`ref/paseo/packages/protocol/src/agent-deep-link.ts`、`ref/paseo/packages/app/src/notification-open/`、`ref/paseo/docs/notifications.md` | payload 前缀与路由见 D4 |
| 推送 | Expo/FCM 离线推送（`register_push_token`） | — | — | `ref/paseo/packages/protocol/src/messages.ts`（`register_push_token`、`push.unregister.request`）、`ref/paseo/packages/app/src/push-notifications/` | 依赖 Paseo 自家推送服务，Cuplivo 无对应通道（D4） |
| 通知 | 回前台时汇总错过的 attention | ◻ | P4（D4） | `ref/paseo/packages/protocol/src/agent-attention-notification.ts`、`ref/paseo/docs/notifications.md`；agent 目录 attention 状态见 `agent 目录` 行 | Cuplivo 本地行为（重连后汇总角标 + toast），无独立 RPC |
| 通知 | Android 前台服务常驻连接（默认关闭） | ◻（评估） | P7（D4） | 无对应 Paseo RPC；后台限制背景见 `ref/paseo/docs/notifications.md`、`ref/paseo/docs/android.md` | Cuplivo 本地能力，非协议项 |
| 多 host 路由 | `hosts.list/add/update/remove`、`hosts.route.open/frame/close`、`hosts.link.open/ack` | — | — | `ref/paseo/packages/protocol/src/hosts.ts`、`ref/paseo/packages/protocol/src/binary-frames/host-route.ts`（opcode 0x30）、`ref/paseo/docs/connected-hosts.md` | 由「一 host 一助手」取代（§3.6）；host 设置页只读展示 connected hosts 列 P6 可选（§3.6） |
| Hub | `hub.management.daemon.connect/get_status/disconnect/permissions.update`、`hub.execution.agent.create/validate/control`、`hub.execution.agent.update/stream` | — | — | `ref/paseo/packages/protocol/src/messages.ts`（`hub.management.*`、`hub.execution.*`）、`ref/paseo/docs/hub.md`、`ref/paseo/docs/permissions.md` | 属于 Paseo Hub 服务端集成与控制面，非客户端功能（原稿结论维持，RPC 名已按源码补确切） |
| 命令面板/快捷键 | command center（宿主内置条目：agent/workspace/root 贡献、文件搜索） | ◻ | P7 | `ref/paseo/packages/app/src/command-center/command-center.tsx`、`ref/paseo/packages/app/src/command-center/registry.ts`、`ref/paseo/packages/app/src/command-center/sections.ts`、`ref/paseo/packages/app/src/actions/internal/action-registry.ts`、`ref/paseo/packages/app/src/core-actions/` | app 侧 registry，无独立 RPC；有手机端结果面，移动 simplified 版与否 P0-4 待补核，分期按桌面 P7 保守定 |
| 命令面板/快捷键 | 键盘快捷键 registry 与覆盖设置 | ◻ | P7（桌面） | `ref/paseo/packages/app/src/keyboard/use-shortcuts.ts`、`ref/paseo/packages/app/src/keyboard/shortcut-override-store.ts`、`ref/paseo/packages/app/src/screens/settings/keyboard-shortcuts-section.tsx`、`ref/paseo/docs/keyboard-shortcuts.md` | 插件 `addKeybinding` 经此 registry 生效（见插件贡献点行） |
| 外观 | 主题/字号/布局（宿主级） | — | — | `ref/paseo/packages/app/src/appearance/`、`ref/paseo/packages/app/src/screens/settings/host-appearance-section.tsx`、`ref/paseo/packages/app/src/screens/settings/appearance/` | 跟随 Cuplivo 主题系统 |
| 引导/更新日志 | onboarding、changelog | — | — | `ref/paseo/packages/app/src/onboarding/`、`ref/paseo/packages/app/src/changelog/`、`ref/paseo/packages/app/src/app/welcome.tsx` | Cuplivo 自有 |
## 8. 安全与隐私

- 信任锚：`daemonPublicKeyB64` + `serverId` 随 host 保存；首次 protected 握手成功后**永久钉住**，之后不接受 legacy。
- 凭据（密码、tailcat 地址、配对链接）视为能力：不回填输入框、不写日志、诊断脱敏、二维码仅对话框内展示。
- `localCredential` 只在回环/unix/pipe 使用；绝不经 relay。
- 文件 API 由 daemon 拒绝 `$PASEO_HOME` 敏感文件；客户端不绕过、不缓存这些路径。
- 同步/备份：host 记录随助手 payload 走（地址、公钥、`serverId`、安全钉住状态），**密码不同步、不备份**（D2）。注意配对 offer 对未设密码的 daemon 等同于 owner 凭据，所以设置页在"未设密码 + relay"组合下给出提醒，建议用户给 daemon 设密码。
- 第三方许可：Paseo Apache-2.0。移植的是协议常量/结构而非 TS 源码，但若逐字复制其夹具/算法片段，需在 `THIRD_PARTY_NOTICES.md` 保留版权与 NOTICE。

## 9. 测试与 CI 策略

遵守"能在 GitHub Actions 跑的都不在本地跑"：开发提交后由 Actions 验证。

| 层级 | 内容 | 位置 |
| --- | --- | --- |
| 纯逻辑单测 | Noise 夹具（Paseo 自带向量）、记录分块边界（0/1/65513/65514/多块）、帧层、LEB128/diff 解码、host-target 解析、timeline 副本状态机（场景表） | `test/core/services/paseo_client/` |
| 守卫测试 | 协议层目录禁止 import `package:flutter`；所有 `isDeepSeekHarness` 调用点已分类；host 凭据不出现在 `toString`/日志 | `test/` |
| 契约测试 | 同一批 JSON 夹具由 Paseo 的 zod schema 生成（CI 里在 `ref/paseo` 版本上跑一个小 TS 脚本输出），Dart 解析后必须无损往返 | `test/core/services/paseo_client/contract/` |
| 真实 daemon 集成 | CI 中安装 `@getpaseo/cli@0.20.2`，临时 `PASEO_HOME` 启动 daemon，Dart 集成测试走完 配对→列表→建 agent→发消息→权限→终端；agent 侧用什么假 provider 需在 P0 确认（Paseo 测试 harness 见 `docs/ad-hoc-daemon-testing.md`） | `integration_test/` + 新 workflow job |
| Widget 测试 | 配对页、设置页、时间线各条目、权限卡、composer、侧栏；桌面/移动各一套；真实 I/O 一律 `tester.runAsync`；禁止固定 sleep，轮询条件 | `test/features/coding_agent/` |
| 视觉验证 | 截图只通过 Actions 产出再审阅（规则 §1） | workflow artifact |
| 本地化门禁 | `translate.py check` | CI |
| Windows | 新增测试按 AGENTS.md 的 POSIX/路径经验写（`p.equals`，不写死 `/`） | — |

每个阶段的"完成"定义都含：`dart format`（用 CI 钉的 SDK）、`dart analyze --fatal-infos`、相关测试集绿、`pr-check.yml` 绿。

## 10. 风险登记

| 风险 | 影响 | 缓解 |
| --- | --- | --- |
| X25519 无现成实现 | 阻塞 relay | P0 spike；回退 `cryptography` 包 |
| 协议体量大且仍在演进（0.20.x） | 持续漂移成本 | 钉死代际 + feature gate；未知变体保真丢弃；P8 之后每版做差异审计 |
| 离线推送不可得 | 应用被杀后收不到 agent 完成通知 | 按 D4：设置页写明；回前台汇总；Android 可选前台服务（P7，默认关）；iOS 只在前台/短后台 |
| 时间线规模 | 内存/渲染卡顿 | 分页 + 视口虚拟化（复用 `ViewportBlockList` 思路）；assistant 文本合并渲染有上限 |
| 工具卡片抽取重构 | 回归现有聊天 | 先加表征测试，再抽；两个适配器共用同一卡片；改动限于展示层 |
| `isDeepSeekHarness` 调用点众多 | 漏改导致 host 助手被当成聊天助手 | P2 交付调用点表 + 守卫测试 |
| 凭据同步 | 密码外泄面扩大 | 按 D2：密码只存设备本地，不同步、不备份 |
| provider 图标品牌/许可 | 发布合规 | 按 D6：默认字母头像，逐个核对后才换官方图标 |
| 误停本机 daemon | 杀掉正在跑的 agent | 按 D3：停止/重启放在二次确认后，并列出正在运行的 agent 数 |
| 桌面 Linux 无内嵌 WebView | 浏览器相关功能受限 | 该能力降级为"在系统浏览器打开"，沿用 harness 现有处理 |
| 单一 daemon 版本 vs 用户装的版本 | 用户 daemon 旧 | `needsUpgrade` 状态 + 引导（升级命令文案，不自动执行） |

## 11. 分期（分层交付，每期端到端可用，前一期稳定后才叠加）

| 期 | 交付 | 验收 |
| --- | --- | --- |
| **P0 勘察与地基** | ① X25519/Noise spike，夹具通过 ② CI 真实 daemon 夹具与假 provider 方案 ③ ADR `0023-paseo-client.md`（决策 §3、§4.2 选型、数据存储、同步/备份处置） ④ **用 `ref/paseo/docs` + `packages/app/src` 路由逐项核实并冻结 §7 矩阵** ⑤ 每个 `isDeepSeekHarness` 调用点清单 ⑥ Kelivo 目标对新 `kind` 的处置结论 | spike 通过；ADR 评审；矩阵冻结 |
| **P1 协议层** | transport（直连/relay/unix/pipe）、帧层、连接生命周期、owned subscription、RPC 关联、目录同步、时间线副本；全部纯 Dart + 测试 | 对真实 daemon：连接→`server_info`→列 agents→订阅一条 timeline→断线重连恢复 |
| **P2 Host=助手** | `AssistantKind.codingAgentHost`、新建菜单第四项、`CodingAgentHostPairingPage`、`CodingAgentHostProvider`、列表在线点、`_handleOpenOwner` 分支、设置页"连接"分区、ARB 四语言 | 移动/桌面都能：新建→配对（扫码/链接/直连/本机）→出现在助手列表→显示在线 |
| **P3 只读工作台** | 项目/工作区/agent 列表；`AgentTimelineView` 全部 10 条目 + 11 工具详情；工具卡展示模型抽取；reasoning/question 公共组件抽取 | 与 Paseo App 同 daemon 并排对照，时间线内容一致；重连后补齐不重复 |
| **P4 可交互** | 创建 agent、发送/打断/steer/排队、权限四类、选项控件、斜杠命令、`@` 补全、图片/文件附件、rewind/fork/provider switch、归档/重命名/置顶、attention 本地通知、Cuplivo ASR 听写 | 完整跑通一次"让 Claude Code 改文件并批准权限"的回合 |
| **P5 工作区能力** | 文件树/预览/编辑/上传下载、git 与 diff 流、PR/forge、review 评论、终端（含回放与 resize 策略）、子 agent/后台任务、脚本与 setup、新建工作区向导 | 对应矩阵 P5 行全部勾掉 |
| **P6 管理面** | host 设置其余分区：provider 安装/诊断/用量、daemon 管理、插件、schedules/loops/聊天室、tunnel、浏览器反向驱动、SSH（桌面）、本机 daemon 启停 | 矩阵 P6 行全部勾掉 |
| **P7 打磨** | 桌面快捷键/命令面板、并入 `DesktopHomePage` 一级 tab 的评估、磁盘缓存冷启动、实时语音评估、Android 前台服务评估、a11y、性能基准（`test/perf/*_bench.dart`） | 基准与体验预算达标 |
| **P8 发布** | 版本号 bump（`pubspec.yaml`）、`CHANGELOG.md` 与 `CHANGELOG_CN.md` 同步、`THIRD_PARTY_NOTICES.md`、README 文案、`release.yml` 回归 | 发版 checklist（AGENTS.md "Releases"） |

P0 的任何一项不通过（尤其 X25519 与 relay 的可行性），先回到本计划改方案，不进入 P1。

## 12. 维护流程

- 每次 Paseo 新版：对比 `packages/protocol/src/messages.ts` 与 `server_info.features`，更新 `server_requirements.dart` 与契约夹具；差异记入 `docs/design/cupaseo/protocol-audit-<version>.md`。
- 本功能与 Kelivo 上游 re-base 的关系：协议层与 UI 全在新目录，触碰上游文件的点只有 `assistant.dart`、助手列表两处菜单、`home_page.dart` 的拦截分支、`main.dart` 的 provider 接线、ARB。这几处在 `docs/rebase-runbook.md` 里登记为该功能的"重放单元"接触面，便于下次 re-base 作为一个单元重放。

## 13. 已定决策（原"待拍板项"，按推荐方案定稿）

以下六项原为开放问题，现按推荐方案定稿。P0 的 ADR（`docs/adr/0023-paseo-client.md`）原样收录这些决定；以后要推翻任何一项，先改 ADR 再改代码。

### D1 工作台形态：两端都先用整页路由

- **决定**：移动端和桌面端第一版都从 `HomePage._handleOpenOwner` 推入 `CodingAgentWorkbenchPage`。桌面端页面内部用 `DesktopAdaptivePanes` 三栏。P7 再评估是否并入 `DesktopHomePage` 的 `IndexedStack`，成为一级 tab。
- **理由**：harness 已经验证过这条路径（先收抽屉再推路由），不碰 `HomePageController`、`currentConversation`、群聊、聊天背景，对现有聊天的影响面最小。一开始就并入一级 tab，要同时改桌面导航栏、侧栏 tab 总线和 side panel 的 per-conversation 作用域，与 P2/P3 的主线工作耦合太深。
- **代价**：桌面端在工作台和聊天之间切换要靠返回，会有割裂感。P7 用真实使用感受决定是否并入。

### D2 凭据：密码只存设备本地，其余随助手同步

- **决定**：
  - **随 `assistant_rows.payload` 同步和备份**：`serverId`、`daemonPublicKeyB64`、传输地址（relay endpoint / 直连 URL / tailcat 地址）、`minimumSecurityMode` 与钉住状态、`passwordRequired` 布尔。
  - **不同步、不备份**：daemon 密码。存设备本地的 `<ApplicationSupportDirectory>/coding_agent/host-secrets.json`，按助手 id 索引，POSIX 上权限 `0600`，不在任何备份根目录下。这与 `FileHarnessTailcatIdentityStore` 的先例一致。不用 `flutter_secure_storage`：仓库里它只服务备份密码，并且 macOS（钥匙串弹窗）和 Linux（keyring 解锁）都要专门的原生通道才能用，为一个可重新输入的密码再引入这层复杂度不值得。
  - 新设备收到同步来的 host 助手时，如果 `passwordRequired == true` 而本地没有密码，状态显示为 `needsAuth`，打开后弹出密码输入框，验证通过才写入本地文件。
  - 删除助手时，同步删除本地密码条目；同步回收站恢复助手时不恢复密码（需重新输入）。
- **理由**：daemon 密码是 owner 级凭据，同步会把它扩散到所有已配对设备和所有备份档案（包括导出给 Kelivo 的档案）。地址和公钥是用户在每台设备上都想要的东西，丢了会逼用户逐台重新配对。
- **附带要求**：
  - "未设密码 + relay"组合下，持有配对 offer 就等于拥有 owner 权限，而 offer 是随助手同步的。设置页"连接"分区对这种组合显示常驻提醒，建议给 daemon 设密码（可直接调用 `daemon.auth.password.set`）。
  - 守卫测试：host 密码不出现在 `Assistant.toJson()`、备份导出和同步载荷中。

### D3 本机 daemon：只连接已运行的；P6 加"启动"，停止要二次确认；不内置 daemon

- **决定**：
  - P2：桌面端只检测并连接已运行的本机 daemon（读 `paseo.pid` 与 `local-credential`）。
  - P6：如果 PATH 上能找到 `paseo` CLI，未运行时给出"启动本机 daemon"，执行 `paseo daemon start`，以独立进程运行，Cuplivo 退出后它继续运行。
  - P6："停止/重启"放在 host 设置的 Daemon 分区，二次确认对话框写明"会终止 N 个正在运行的 agent"（N 取自当前 agent 目录）。
  - 不内置 daemon，不替用户安装 CLI。CLI 未安装时只展示官方安装命令文案，可一键复制。
- **理由**：daemon 是 Node 进程，`@getpaseo/server` 未打包时约 50 MB，并且要求 Node ≥ 22.16，打进五端安装包不现实，移动端也跑不了。Paseo 自己把"未经许可不要重启主 daemon"列为铁律，因为重启会杀掉所有 agent，所以停止必须显式确认。daemon 独立于 Cuplivo 存活，符合"关掉客户端不影响 agent"的预期。

### D4 通知：只在 App 存活期间通知；回前台补汇总；Android 常驻连接为可选项

- **决定**：
  - 不接离线推送（Expo/FCM 依赖 Paseo 自家推送服务，`register_push_token` 不实现）。
  - App 存活期间：`agent_attention_required`（完成 / 出错 / 需要权限）经 `NotificationService` 发本地通知，新增 payload 前缀 `agent-attention:<assistantId>:<agentId>`。点击后打开对应助手的工作台并定位到该 agent。用户正在看的那个 agent 不弹通知。
  - 回到前台：重连后用 agent 目录里的 attention/未读状态，在助手列表和工作台里显示角标，并用一条汇总 toast 列出离开期间需要处理的 agent 数量。
  - Android：P7 提供"后台保持连接"开关，默认关闭，开启后用前台服务和常驻通知维持连接。iOS 不做，系统限制下只能前台或短暂后台。
  - 设置页明确写出"应用被系统结束后不会收到通知"。
- **理由**：没有推送通道，只能把"App 活着时及时，回来时不漏"做好。Android 常驻连接耗电，必须由用户主动开启。

### D5 插件：管理面完整支持；UI 贡献只支持声明式

- **决定**：
  - **完整支持**：插件目录、注册表、安装、启用/停用、required、日志、设置（`plugin.*`）、`plugin.rpc.*` 调用与订阅（含二进制 payload `0x20–0x22`）、`plugin.notification`。
  - **声明式贡献支持**：按钮、徽章、通知、slash 命令、composer pill 这类只需要数据描述的贡献，用 Cuplivo 组件渲染。
  - **`plugin` 时间线条目**：渲染为通用卡片，显示插件名、kind 和可折叠的 `data` JSON。
  - **不支持**：需要执行插件 JS/React bundle 的贡献（`client-bundles/`、自定义 workspace panel、sidebar view 等）。在对应位置放一行说明"此插件界面需要在 Paseo App 中查看"，不静默吞掉。
  - P0-4 冻结矩阵时，要逐项确认 Paseo 的每种贡献点属于声明式还是执行式，结果写进矩阵。
- **理由**：Flutter 无法执行 React 组件。为此内嵌 JS 引擎加 WebView 桥，等于在 Cuplivo 里重建 Paseo 的插件运行时，违反"UI 用 Cuplivo 原生组件"的本地化要求，长期维护成本也最高。

### D6 provider 图标：默认字母头像，核对许可后再逐个换官方图标

- **决定**：
  - 所有 provider 默认用字母头像，复用 `AssistantAvatar` 现有的文字头像能力，配色从 provider id 稳定派生。
  - 不从 `ref/paseo/packages/app/src/assets` 复制品牌图标：Paseo 代码是 Apache-2.0，但品牌标识属于各厂商的商标，不受这份许可覆盖。
  - 只有当某厂商的品牌指南明确允许第三方客户端使用时，才把它的官方图标放进 `assets/icons/`，并在 `THIRD_PARTY_NOTICES.md` 登记出处。这项核对放在 P6 之前完成。
  - 图标映射用 Paseo `provider-icon-names.ts` 里的 provider id，保证名称一致。
- **理由**：先保证发布合规，后补视觉。字母头像在 Cuplivo 里已有现成实现，不增加新组件。

## 14. 本文档落盘范围

仅新增本文件 `docs/design/cupaseo/plan.md`；未修改任何代码、依赖、ARB、changelog 或其他文档。
