# P0-2：真实 Paseo daemon 集成方案（CI 设计）

> 状态：**设计稿，未实施**。本文只定方案，不改任何 workflow 文件、不跑测试。
> 目标 daemon：`@getpaseo/cli@0.20.2`（`docs/design/cupaseo/plan.md` §3.3 钉死）。
> 依据：`ref/paseo/docs/ad-hoc-daemon-testing.md`、`ref/paseo/packages/server/src/server/test-utils/`
> 及 CLI 的 `lifecycle.e2e.test.ts`（0.20.3 源码树，差异见 §9）。

## 0. 结论速览

| 问题 | 结论 |
| --- | --- |
| CI 里装什么 | `actions/setup-node@v4`（Node 22）+ `npm install -g @getpaseo/cli@0.20.2`，已核实 npm 上存在该版本，`engines: node >=22.16.0` |
| daemon 怎么起 | 临时 `PASEO_HOME` + 先写 config 再 `paseo daemon start --home … --timeout 30`（托管模式，后台常驻、supervisor 拉起），不用前台 `daemon run` |
| 假 provider 可行吗 | **可行，但只能走 ACP 外部进程路线**：published CLI 无法注入进程内 fake（见 §3）；在 `config.json` 里注册一个 `extends: "acp"` 的假 agent 可执行文件，daemon 用生产代码的 ACP adapter 跟它对话，权限/消息/终端全链路都是真的 |
| 端口怎么隔离 | 首选 `daemon.listen = 127.0.0.1:0`，OS 分配空闲端口，起好后从 `paseo --json status` / `paseo.pid` 读实际端口（§9 待 spike 确认 0.20.2 支持此读法）；备选从 20000–32000 预挑空闲端口（Paseo CLI 自己的 e2e 做法） |
| workflow 形态 | **独立 workflow**（推荐），同 `pr-check.yml` 触发条件但加 `paths:` 过滤，非 required check 起步；理由见 §6 |
| Dart 测试放哪 | `integration_test/cupaseo/paseo_daemon_e2e_test.dart`，纯 Dart 协议层直连 `ws://127.0.0.1:<port>/ws`，宿主上 `flutter test` 可跑（不用真机/`flutter drive`） |

## 1. 安装（GitHub Actions）

```yaml
- uses: actions/setup-node@v4
  with:
    node-version: '22'          # @getpaseo/cli@0.20.2 要求 node >=22.16.0
- run: |
    node --version              # 打印留痕；若 <22.16 立刻红
    npm install -g @getpaseo/cli@0.20.2
    paseo --version             # 仅打印，不硬 gate（输出格式未核实）；版本硬断言在 Dart 用例里对 server_info.version 做
```

要点：

- **不要**用 `cache: npm`：仓库根没有 `package.json`/`package-lock.json`，setup-node 的 npm cache 需要 lockfile 才有意义；全局装一个包约几十秒，先不缓存，分钟数紧了再加 `~/.npm` keyed cache。
- Flutter 侧与 `pr-check.yml`/`release.yml` 一致：`subosito/flutter-action@v2` + `FLUTTER_VERSION: '3.47.6'` + `cache: true`，新 workflow 里复制一份 env（两处必须同步，文档注明，不要为此先抽 composite action——过早抽象）。
- `flutter pub get --enforce-lockfile` 与现有门禁一致，Dart 用例要 import `lib/core/services/paseo_client/`（P1 落地后）。

## 2. 临时 PASEO_HOME 启动 daemon（外部 CLI 路线）

依据 `ref/paseo/packages/cli/src/commands/daemon/lifecycle.e2e.test.ts` 的 `configure()` / `fixture()`——这是 Paseo 官方对“外部进程方式起隔离 daemon”的现成做法，CI 直接照抄其命令序列：

```bash
export PASEO_HOME="$RUNNER_TEMP/paseo-home"          # 每 run 独一，runner VM 本身也是一次性
mkdir -p "$PASEO_HOME"
# 1) 先写厂商配置（含假 provider，见 §3）：$PASEO_HOME/config.json
# 2) 再用 CLI 写 daemon 配置（官方 e2e 同款五项）：
paseo daemon config set daemon.listen       "127.0.0.1:0"      --home "$PASEO_HOME"
paseo daemon config set daemon.relay.enabled "false"           --home "$PASEO_HOME"
paseo daemon config set features.webUi.enabled "false"         --home "$PASEO_HOME"
paseo daemon config set features.dictation.enabled "false"     --home "$PASEO_HOME"
paseo daemon config set features.voiceMode.enabled "false"     --home "$PASEO_HOME"
# 3) 托管模式启动（supervisor-entrypoint.js），--timeout 是就绪 deadline：
paseo daemon start --home "$PASEO_HOME" --timeout 30           # 输出 JSON: pid / listen / logPath
```

备选与注意：

- `paseo daemon run --home …` 是前台 deployment 模式（`daemon/start.ts` 的 `daemonRunCommand`），适合容器入口，不适合 CI step（会挂住 step）。CI 用托管 `start`。
- 所有命令**显式 `--home`**，同时设 `PASEO_HOME` 环境变量给 Dart 进程读；并显式清掉可能污染路由的 `PASEO_HOST`、`PASEO_LISTEN`、`PORT`（lifecycle 测试专门用“poisoned env”验证过 `--home` 隔离，CI 里干脆清干净，不要依赖优先级）。
- 顺序风险：`daemon config set` 会不会覆盖手写的 `config.json` 里 `agents.providers`？未核实。稳妥顺序是“先 config set 五项 → 再写 config.json 的 providers → start”；若 spike 发现覆盖，交换顺序即可，两种都不需要改命令本身（§9-3）。
- 默认端口是 `127.0.0.1:6767`（`ref/paseo/packages/server/src/server/config.ts:40` `DEFAULT_PORT`），CI 必须改掉，绝不能用 6767（与 ad-hoc 文档“Never hardcode”一致）。
- 停止（`if: always()`）：`paseo daemon stop --home "$PASEO_HOME" --force --timeout 10`；失败时把 `$PASEO_HOME/daemon.log` 作 artifact 上传。
- job 级 `timeout-minutes: 20` 兜底：daemon 万一挂死不会无限烧分钟数。

### 就绪探针（轮询，不许固定 sleep）

```bash
for i in $(seq 1 30); do
  # status 已连接且 worker 存活（lifecycle 测试 liveStatus() 的判定条件）
  paseo --json status --home "$PASEO_HOME" \
    | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["connectedDaemon"]=="reachable" and s.get("workerPid")'
  [ $? -eq 0 ] && break
  sleep 1   # 探针间隔 1s 可接受；总超时由循环次数定死的 30s 是探针预算，不是断言等待
done
# 从 paseo.pid（{pid, startedAt, listen, …}）读实际端口，导出给 Dart：
LISTEN=$(python3 -c 'import json;print(json.load(open("'$PASEO_HOME'/paseo.pid"))["listen"])')
```

- 第二道闸在 Dart 侧：WS 连上后轮询 `hello → server_info` 且 `getProvidersSnapshot` 里假 provider 的 `status != "loading"`（ad-hoc 文档 gotcha #2：启动后 provider 是后台异步探测的，第一拍大概率在 loading；ACP 探测 5–15 秒）。两道都完成才进用例，超时报错要写明“哪一步没等到”。

## 3. 假 provider 方案（核心判断）

Paseo 的测试世界里有两层“假”，可行性完全不同：

### 3.1 进程内 FakeAgentClient —— published CLI 用不了

- 文件：`ref/paseo/packages/server/src/server/test-utils/fake-agent-client.ts`（`createTestAgentClients()` / `createTestAgentClient()`，`FakeAgentSession` 实现 `AgentSession`：`run/startTurn/subscribe/streamHistory/respondToPermission`，按 prompt 文本回确定性文本、按 mode 决定是否发 `permission_requested`）。
- 注入方式：进程内 `createTestPaseoDaemon({ agentClients: { mock: provider } })`（`test-utils/paseo-daemon.ts`；默认就是这组 fake，`listen: 127.0.0.1:0`、临时 home、`relayEnabled: false`、20 秒启动超时、EADDRINUSE 重试 8 次）。
- **问题**：这是 TypeScript 测试代码，只能在源码树里 `npx tsx packages/server/src/…` 跑（ad-hoc 文档 gotcha #5）。`npm install -g @getpaseo/cli` 装的是构建产物，daemon 的 provider 注册表写死在包内，没有开关能把 `FakeAgentClient` 塞进去。CI 要用这条路，就得在 Actions 里 clone+build 整个 `ref/paseo` monorepo——而 `ref/` 是本地参照物，不在仓库里（CI 拿不到），且构建成本远高于下文方案。**仅作备选**：万一 ACP 路线覆盖不到某个行为（§9），才在本地 spike 时用它验证预期，不作为常驻 CI。

### 3.2 ACP 外部假 agent —— 推荐路线，published CLI 可用

daemon 支持通过 `$PASEO_HOME/config.json` 注册自定义 provider（`ref/paseo/docs/custom-providers.md` §ACP providers）：

```json
{
  "version": 1,
  "agents": {
    "providers": {
      "fake-acp": {
        "extends": "acp",
        "label": "Fake ACP (CI)",
        "command": ["node", "<repo>/integration_test/cupaseo/fixtures/fake_acp_agent.cjs"],
        "options": { "supportsMcpServers": false },
        "models": [{ "id": "fake-model", "label": "Fake Model", "isDefault": true }]
      },
      "claude":   { "enabled": false },
      "codex":    { "enabled": false },
      "copilot":  { "enabled": false },
      "opencode": { "enabled": false },
      "pi":       { "enabled": false }
    }
  }
}
```

- 禁用内置 provider 的理由：CI 机器上没有 claude/codex 等二进制与凭据，它们的 catalog 探测白白等（每 provider 最长 2 分钟，`custom-providers.md`）。`enabled:false` 是官方字段（built-in 与 custom 通用）。
- 可行性证据（均为已核实源码）：
  - 现成 fixture 之一：`ref/paseo/packages/server/src/server/daemon-e2e/acp-echo-fixture.cjs`——零依赖 CommonJS，stdio NDJSON JSON-RPC，实现 `initialize`/`session/new`/`session/prompt`，prompt 时发 `session/update` 的 `agent_message_chunk`（`echo: <text>`）再回 `end_turn`。**这已经能驱动“发消息→收回复→idle”全链路**。
  - 另一个：`.../agent/providers/test-utils/fake-acp-agent.mjs`（用 `@agentclientprotocol/sdk`，场景由 argv JSON 控制，含 `config_option_update`），证明 ACP adapter 对 `models/modes/configOptions` 的协商面。
  - 权限：daemon 侧 ACP adapter（`agent/providers/acp-agent.ts` 的 `requestPermission`）会把 agent 的权限请求透传成 WS 的 `permission_requested` 事件，`acp-agent.test.ts:1620` 有用例「passes generic ACP permission requests through to the user」。即**假 agent 发起 `session/request_permission` → daemon 翻译 → Dart 客户端收到并能回应**这条链是生产代码路径，CI 能真测。
- 需要新写的 fixture（P1 交付，~100 行内，零依赖 CJS，照 `acp-echo-fixture.cjs` 的写法扩展；落地时按 Apache-2.0 在 `THIRD_PARTY_NOTICES.md` 登记）：
  - `initialize` → `{protocolVersion:1, agentCapabilities:{loadSession:true}, authMethods:[]}`
  - `session/new` → `{sessionId, models:{availableModels:[{modelId:"fake-model",…}], currentModelId}, modes:{availableModes:[{id:"default",…}], currentModeId:"default"}}`（确切形状对 `acp-agent.ts` 的解析，spike 时核；`fake-acp-agent.mjs` 返回 `modes:null, models:null` 也能跑，不行就先 null、models 只靠 config.json 的静态 `models` 字段）
  - `session/prompt`：文本含标记 `__permission__` 时，先以**请求**形式发 `session/request_permission`（带 `toolCall{toolCallId,title}` 与 `options[allow_once/reject_once]`），等 daemon 回 `outcome.selected`，再发 chunk `permission-result:<optionId>` 后 `end_turn`；否则回 chunk `echo: <text>` 后 `end_turn`。用 prompt 标记选场景，不用环境变量（确定性、Dart 侧可控）。
  - `session/cancel` → `{}`；未知 method → `{}`。
- 终端不需要假 provider：`create_terminal_request{cwd, name?, command?, args?}`（`packages/protocol/src/messages.ts:3661`）是 daemon 的 PTY 服务，与 agent 无关，CI 里是真终端。
- 客户端版本门槛：daemon 对不带 `appVersion >= 0.1.45` 的客户端隐藏非 legacy provider（ad-hoc 文档 gotcha #1）。Dart 客户端 `hello` 必须带 appVersion（如 `"0.20.2"`，与钉版一致），否则假 provider 在 snapshot 里不可见、建 agent 失败——这本身值得一条断言守护（见用例 2）。

## 4. CI job 设计（完整骨架，仅设计，不落文件）

```yaml
# .github/workflows/cupaseo-daemon-e2e.yml（拟；本次只写文档不新建）
name: Cupaseo Daemon E2E
env:
  FLUTTER_VERSION: '3.47.6'            # 与 pr-check.yml 同值，改时两处同步
on:
  pull_request:
    branches: [master]
    paths:                             # 只在 cupaseo 协议层相关路径上烧钱
      - 'lib/core/services/paseo_client/**'
      - 'integration_test/cupaseo/**'
      - '.github/workflows/cupaseo-daemon-e2e.yml'
  push:
    branches: [master]
    paths: [同上]
  workflow_dispatch:                    # 手动复现/首跑验证随时可用
concurrency:
  group: cupaseo-daemon-e2e-${{ github.ref }}
  cancel-in-progress: true
permissions:
  contents: read
jobs:
  daemon-e2e:
    name: Real daemon integration (fake ACP)
    runs-on: ubuntu-latest
    timeout-minutes: 20
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with: { node-version: '22' }
      - uses: subosito/flutter-action@v2
        with: { flutter-version: ${{ env.FLUTTER_VERSION }}, channel: stable, cache: true }
      - run: flutter pub get --enforce-lockfile
      - run: |
          node --version
          npm install -g @getpaseo/cli@0.20.2
          paseo --version
      - name: Prepare isolated PASEO_HOME + fake provider
        env:
          FIXTURE: ${{ github.workspace }}/integration_test/cupaseo/fixtures/fake_acp_agent.cjs
        run: |
          export PASEO_HOME="$RUNNER_TEMP/paseo-home"
          mkdir -p "$PASEO_HOME" "$RUNNER_TEMP/ws"
          echo "PASEO_HOME=$PASEO_HOME" >> "$GITHUB_ENV"
          # config set 五项（§2）与写 providers config.json（顺序见 §2 注）
          ...
      - name: Start daemon
        run: paseo daemon start --home "$PASEO_HOME" --timeout 30
      - name: Wait ready (probe §2)
        run: |
          # 轮询 status → reachable，再从 paseo.pid 读 listen → 导出
          echo "CUPASEO_TEST_WS_URL=ws://<listen>/ws" >> "$GITHUB_ENV"
          # 端口变量替换由真实 listen 拼装，如 ws://${LISTEN}/ws
      - name: Dart integration test
        run: flutter test integration_test/cupaseo/paseo_daemon_e2e_test.dart
      - if: always()
        name: Stop daemon + upload log on failure
        run: paseo daemon stop --home "$PASEO_HOME" --force --timeout 10 || true
      - if: failure()
        uses: actions/upload-artifact@v4
        with:
          name: paseo-daemon-log
          path: ${{ env.PASEO_HOME }}/daemon.log
```

隔离三件套小结：**临时目录**（`$RUNNER_TEMP/paseo-home` + 独立 workspace 目录、显式 `--home`、清 `PASEO_*`/`PORT` 污染变量）、**端口**（`127.0.0.1:0` 由 OS 分配，`paseo.pid` 回读，绝不用 6767）、**环境变量契约**（`CUPASEO_TEST_WS_URL`、`CUPASEO_TEST_PASEO_HOME`、`CUPASEO_TEST_WORKSPACE` 只从 probe 步骤注入，Dart 侧断言齐全，缺失直接 fail 并写明缺哪个——不许静默 skip 冒充通过）。

Dart 宿主跑法说明：用例只用纯 Dart 协议层（`dart:io` WebSocket，协议层禁 import flutter，plan.md §2），在文件里用普通 `test()` 组织，`flutter test integration_test/cupaseo/…` 在 Linux runner 上即可跑，不需要设备/`flutter drive`。本地无 daemon 时整组 skip 的条件只有一个：`CUPASEO_TEST_WS_URL` 未设置且非 CI——CI job 里它必被设置。

## 5. Dart 集成测试用例清单

顺序即数据流依赖：配对 → 列表 → 建 agent → 发消息 → 权限 → 终端。每例“等条件”一律轮询到命名条件 + 超时报错点名，禁止固定 sleep、禁止短墙钟上限（AGENTS.md 工作规则）；`waitForAgentUpsert(status==idle)` 模式可借鉴 `DaemonClient`（`test-utils/daemon-client.ts`）。

| # | 用例 | 关键断言 |
| --- | --- | --- |
| 1 | 配对 offer | `daemon.get_pairing_offer.request`（`messages.ts:1757`）→ 解析 offer JSON：`v==2`、`serverId` 非空、`daemonPublicKeyB64` 可 base64 解码、`relay.endpoint` 存在。relay 在 CI 禁用，这里只验 offer 形状与解析器，不走 relay 连接 |
| 2 | hello / server_info | 带 `appVersion: "0.20.2"` 的 hello → `server_info.version == "0.20.2"`（版本漂移立刻红）；必需 `features` 集齐（清单以 P1 的 `server_requirements.dart` 为准，plan.md §4.4） |
| 3 | 列 agents（初始） | `fetchAgents({subscribe:{}})` 后为空列表（刚起的干净 daemon）；且此握手不做完后续请求会挂（ad-hoc gotcha #3），本例同时把时机钉死 |
| 4 | provider 快照 | 轮询 `getProvidersSnapshot` 直到 `fake-acp` 的 entry `status != loading` 且可用；模型列表含 `fake-model`、modes 含 `default`。内置 provider 全部 disabled 不出现 |
| 5 | 建 agent | 在临时 workspace 目录以 `fake-acp` 建 agent，带初始 idempotency → 得 agentId；再 `fetchAgents` 该 agent 在列、状态非 error |
| 6 | 发消息（echo） | 发 `hello cupaseo` → timeline 收到 user 条目 + assistant 条目文本含 `echo: hello cupaseo`（fake fixture 的回声）→ agent 回到 idle（轮询条件，超时点名未达状态）。覆盖实时 `agent_stream` 路径 |
| 7 | 时间线权威取回 | `fetch_agent_timeline`（tail）→ 同批 user/assistant 条目齐全且文本一致。覆盖非流式投影路径（plan.md §5.2 的权威取） |
| 8 | 权限允许 | 发含 `__permission__` 标记的消息 → 收到 `permission_requested`（恰一次，id 与工具名符合预期）→ 回 `allow_once` → timeline 出现 `permission-result:allow_once`、agent 回 idle |
| 9 | 权限拒绝 | 同一 agent 再触发一次权限 → 回 `reject_once` → 出现 `permission-result:reject_once` 且回合正常结束（不挂起） |
| 10 | 终端 | `create_terminal_request{cwd: workspace}` → 得 terminalId；订阅终端后写入 `echo cupaseo-terminal\n`（二进制帧）→ 收到的 PTY 输出含 `cupaseo-terminal`；取消订阅/杀终端收尾 |
| 11 | 列表一致性（收尾） | 再次 `fetchAgents`：agent 仍在列、状态 idle。agent 删除/归档 RPC 名到 P1 对协议时确认后补一条清理用例（不阻塞首版） |
| 12 | （可选，拉伸）重连恢复 | 断开 WS 重连 → 重新登记 owned subscription → timeline 按游标取回且 user 条目不重复。对应 plan.md §4.4 的断线重登记；首版可缺，列 P1 stretch |

不覆盖（本 CI 的显式边界）：relay/E2EE 真连接、扫码配对、密码鉴权、`localCredential`、unix socket、真实 claude/codex provider、推送。这些在协议层用夹具单测覆盖（plan.md §9），relay 真链路需要外部 relay 服务，不进常驻 PR 门禁。

## 6. 独立 workflow 与否：建议独立

**建议新建独立 workflow**（`.github/workflows/cupaseo-daemon-e2e.yml`），不塞进 `pr-check.yml`。理由：

1. **触发面不同**：`pr-check.yml` 对每个指向 master 的 PR 与每次 push master 无条件全量跑（analyze+两包全测）。daemon 集成只在动了协议层/其用例时才有意义，独立 workflow 才能用 `paths:` 过滤（§4）。塞进 `pr-check.yml` 内部就只能无条件每次跑，或额外加一个 changes job 做条件门禁——为一个 job 引入一层编排，不值。
2. **失败归属不同**：daemon 首跑不稳、版本漂移（§9）是 cupaseo 自己要收拾的问题。独立成一个 check，红了不会把无关 PR（rebase 单元、l10n、文档）全拦住；稳定后再考虑加 required。
3. **技术栈不同**：`pr-check.yml` 纯 Flutter 栈；新 job 要 setup-node + npm 全局装 CLI + shell 探针脚本，混在一起每个 step 都要绕。独立后各自演进、互不干扰。重复的代价仅 checkout/flutter setup 各一份（分钟级小钱，见 §7），且 Flutter 版本 env 本来就已在 `release.yml` 里重复过一次，仓库已有此惯例。
4. **反方（为何不直接并入）已考虑**：并入的唯一好处是少一个文件和一次 setup。setup 有 flutter cache 兜底，增量不大；而并入导致的每次全量 +20 分钟上限风险，正好撞上本仓库“Actions 配额”这条硬约束（见 §7）。结论同上。

起步姿态：**非 required check** + `workflow_dispatch` 手动可跑。原因：GitHub 上带 `paths:` 的 workflow 若被设为 required、又因路径不匹配未触发，branch protection 对“未上报的必需状态”处理容易卡合并（已知坑）——等它并入 `pr-check.yml`（无路径过滤）或团队确认可接受时再升 required。

## 7. Actions 配额影响

数字为估算（单次 Linux runner，1× 倍率；仓库可见性/计费以 Settings → Billing 为准，本文未核实，配额耗尽时按全局规则停并通知用户）：

| 成本项 | 估算 |
| --- | --- |
| checkout + setup-node + setup-flutter（有 cache） | ~1–2 min |
| `npm install -g @getpaseo/cli@0.20.2`（含 server 包，~50 MB 级） | ~0.5 min |
| `flutter pub get --enforce-lockfile` | ~0.5 min |
| daemon 启动+探针+假 ACP 探测 | ~0.5 min |
| Dart 集成测试本体（12 例内含多轮询等待） | ~1–2 min |
| **单次合计** | **~4–6 min Linux 分钟** |

控制手段（已写进 §4 骨架）：

- **`paths:` 过滤是大头节省**：P0 阶段绝大多数 PR（文档、rebase 单元、l10n、非 cupaseo 功能）触发不到该 workflow，增量配额约等于 0。协议层活跃期（P1）每次相关 PR 约 +5 min。
- `timeout-minutes: 20`：挂死的 daemon 最多烧 20 min，不会失控。
- `concurrency: cancel-in-progress`：同一 PR 连推时只留最新一次，旧运行立刻取消（已跑部分照常计费，但不再跑满）。
- 同触发条件跑 push master：paths 同样生效；基线回合（rebase 改写 master）若恰好动了协议层文件，会实跑一次——这是想要的行为（给新基线一次真实 daemon 验证）。

## 8. 依据文件索引

| 文件 | 用了什么 |
| --- | --- |
| `ref/paseo/docs/ad-hoc-daemon-testing.md` | 进程内 harness 总纲；gotcha #1 appVersion 门槛、#2 快照异步、#3 先 fetchAgents、#4 端口用 0、#7 ACP 探测耗时 |
| `ref/paseo/packages/server/src/server/test-utils/paseo-daemon.ts` | `createTestPaseoDaemon`：临时 home/staticDir、`127.0.0.1:0`、默认 fake clients、relay 关闭、启动超时与重试、§3.1 备选路线 |
| `ref/paseo/packages/server/src/server/test-utils/fake-agent-client.ts` | `FakeAgentClient`/`FakeAgentSession` 行为面（§3.1 为何不可用于 published CLI）；其权限/回合语义供 §5 用例预期对齐 |
| `ref/paseo/packages/server/src/server/test-utils/daemon-client.ts` | `DaemonClient` 方法名（`getProvidersSnapshot`/`fetchAgents`/`createAgent`/`sendMessage`/`waitForAgentUpsert`）供 Dart 协议层命名对齐 |
| `ref/paseo/packages/server/src/server/daemon-e2e/acp-echo-fixture.cjs` | 零依赖 ACP echo 假 agent 的模板（§3.2 新 fixture 的蓝本） |
| `ref/paseo/packages/server/src/server/agent/providers/test-utils/fake-acp-agent.mjs` | SDK 版假 ACP（models/modes/configOptions 协商形状参考） |
| `ref/paseo/packages/server/src/server/agent/providers/acp-agent.ts` + `acp-agent.test.ts:1620` | 权限透传生产路径证据 |
| `ref/paseo/packages/cli/src/commands/daemon/lifecycle.e2e.test.ts` | 外部 CLI 起隔离 daemon 的官方 e2e：`configure()` 五项配置、`start/status/stop`、`--home` 隔离、空闲端口预挑、poisoned env |
| `ref/paseo/packages/cli/src/commands/daemon/{start.ts,local-daemon.ts,status.ts}` | `daemon start/run` 语义、已删 flag 清单（`--port` 等不可用，必须走 config set）、status 的 reachable/workerPid 判定 |
| `ref/paseo/docs/custom-providers.md` | `config.json` 的 `agents.providers` 结构、`extends:"acp"`+`command`、`enabled:false`、catalog 2 分钟超时 |
| `ref/paseo/packages/protocol/src/messages.ts` | `create_terminal_request:3661`、`daemon.get_pairing_offer.request:1757`、`daemon.get_status.request:1750` 线协议形状 |
| `ref/paseo/packages/server/src/server/config.ts:40` | `DEFAULT_PORT = 6767`（CI 必须避开的默认） |
| `.github/workflows/pr-check.yml` | `FLUTTER_VERSION 3.47.6`、触发条件、cache 与 pub get 门禁的现行惯例（新 workflow 照此对齐） |
| `docs/design/cupaseo/plan.md` §3.3、§4.4、§9 | 版本钉死、必需 features 集、真实 daemon 集成在测试策略里的位置 |

## 9. 版本差异与待 spike 核实项（诚实标注，首个实现 PR 时逐条消）

**版本背景（重要）**：plan.md 钉的是 **0.20.2**，其中 “真实 daemon 集成” 一行写 CI 装 `@getpaseo/cli@0.20.2`；但本地参照树 `ref/paseo` 当前是 **0.20.3**（根与 `packages/cli/package.json` 均为 0.20.3）。npm 上 `@getpaseo/cli@0.20.2` 确实存在（已核实：`engines.node >=22.16.0`，tarball 可达）。本文 §2/§4 的命令面核实自 0.20.3 源码，故：

1. **0.20.2 的 CLI/config 面与 0.20.3 是否完全一致**（`daemon config set` 五个键、`start --timeout`、`status` JSON 的 `connectedDaemon/workerPid/listen`、`paseo.pid` 形状）：未逐一比对。缓解：Dart 用例 2 硬断言 `server_info.version == "0.20.2"`，漂移首跑即红，不会静默错测。是否把钉版升到 0.20.3 以对齐参照树，属 P0 决策，不在本文擅自改（建议随协议差异审计一起定，见 plan.md §12）。
2. **`daemon.listen = 127.0.0.1:0` 经 CLI 托管启动后，能否从 `status`/`paseo.pid` 读回实际端口**：进程内 harness 用的是 `getListenTarget()`，外部路径未亲测；lifecycle e2e 选的是“预挑空闲端口”（并注释了 0 端口在拉起间隙可能被别人抢走）。首选 0 方案，spike 不通则切换备选。
3. **config set 与手写 `config.json` 的先后/覆盖关系**（§2）。
4. **ACP `session/new` 的 models/modes 形状**被 generic adapter 接受的程度；不行时先用 `models:null` + config.json 静态 models。
5. **`session/request_permission` 的 options `kind` 枚举**（`allow_once`/`reject_once` 等）与 daemon→WS 权限事件中 `actions[]` 的映射字段名：以 `acp-agent.ts` 实现为准，Dart 用例 8/9 的断言字段随 spike 结果定。
6. **agent create 对 cwd 的要求**（普通临时目录是否够、是否需 git 仓库）：ad-hoc 示例用 `/tmp`，乐观假设够用，首跑验证。
7. **loopback 无密码 hello** 在 0.20.2 daemon 上是否直接放行（本文假设无密码启动；若需要，改用 `$PASEO_HOME/local-credential` 的 `localCredential` 方式，plan.md §1.1）。
8. **`integration_test/` 在无设备 runner 上以 `flutter test` 直跑** protocol-only 用例的顺畅度（预期可行，§4 已述理由，首跑确认）。

以上任一条 spike 不通，先回本文或 plan.md 改方案再写 workflow；不带着未核实假设直接落 CI（AGENTS.md：「A verdict comes from the run」）。
