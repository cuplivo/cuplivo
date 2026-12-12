# A4｜能力 `events` 的第一片：`generated` 推送

> 状态：设计，待批；不改码。范围只做「一次生成结束」的用量事件，其它事件仍留在
> [`events-and-refresh.md`](../events-and-refresh.md) 的后续切片。
> 依据：`decisions.md` U-Usage-1/2/3/4，[`u-usage-events-spec.md`](u-usage-events-spec.md)。

## 1. 推什么

基础档（`events` + `usage`）一条事件：

```json
{
  "at": 1765500000000,
  "provider": { "id": "deepseek", "name": "DeepSeek" },
  "model": { "id": "deepseek-v3", "name": "DeepSeek V3" },
  "assistant": { "id": "a1b2", "name": "默认助手" },
  "conversation": { "id": "c3d4", "title": "周报草稿" },
  "usage": {
    "input": 12, "output": 3, "cacheRead": 9, "cacheWrite": 0, "total": 24
  }
}
```

- `at`：UTC 毫秒，等于这条 assistant 消息的时间；插件自己用 `cuplivo.clock()` 判北京时间峰谷，宿主**不给** `peak`（U-Usage-4）。
- `usage.input` 是未命中缓存的 prompt（`prompt - cacheRead`），四个分量不重叠，与 `PluginUsageEvent` 今天的算法一致（`plugin_events.dart:65-68`）。
- 名称在**写入时**解析一次：provider/assistant 走 `providerNameOf`/`assistantNameOf`，model 走现有模型目录，取不到就回退 id；会话标题取事件里的快照。账本/事件是历史，不随后续改名重写（`plugin_provider.dart:344-371`）。
- `assistant` 可以是 `null`；`title` 可以是空串；不编造。
- **没有消息正文、没有 `peak`、没有工具调用内容**。基础档与正文完全隔离。

内容档（额外 `chat.read`）在**同一条** `generated` 上多一个字段：

```json
"content": { "user": "……", "assistant": "……" }
```

- 同一个事件名，两种载荷；不新增 `generated.full` 事件名（旧的 `u-usage-events-spec.md` 写的 `.full` 在这里收敛成一个可选字段，少一次订阅/一次 dispatch）。
- 只有 `chat.read` 已授权时字段才存在；没有授权时**没有这个键**，不是空串。
- 实现上 `PluginEvents.emitMessage` 要多一个可选的 `userText`（由 `chat_service.dart:4675-4683` 的调用点从本次请求的用户消息取）；拿不到就只发基础档，不猜、不拼历史。
- 这一条与 `r45-freeze-contract.md:34` 的旧表“`chat.read` 只给计数与用量，不给正文”冲突。按用户最新口径，`chat.read` 的内容档要拿正文；批准后必须同步改冻结表，否则内容档不能上。**这是我唯一不敢默认的地方。**

## 2. 谁能收

- 必须同时满足：manifest 声明 `events` **和** `usage`；已安装、未 broken、已启用（`PluginCatalog.isEnabled`）；对应运行时**已经活着**。
- 内容档再加 `chat.read`；没有它就不带 `content`。
- 只有 `events` 没有 `usage`：`generated` 不投递；`events.subscribe` 直接拒绝并给出可读原因。理由：没有数字的“生成结束”只会诱导插件自己编用量。
- 宿主不因为一条事件去新开 WebView：没有 live runtime 就丢弃（at-most-once）。插件下次渲染时读自己的账本/存储补齐。
- 已安装但禁用、被同步落地但本机没启用、草稿，都不收。

## 3. 怎么送进 WebView

今天桥上只有「页面问宿主」的 `call` 和「页面答渲染」的 `rendered`（`plugin_web_bridge.dart:202-259`），没有宿主主动推。新增一条单向推送：

**shim（`plugin_web_bridge.dart`）**

```js
var listeners = {};
cuplivo.on = function (name, fn) {  // returns Promise<unsubscribe>
  // call events.subscribe through the existing call channel; await the grant,
  // then store fn locally. A denial rejects with a readable reason.
};
window.__cuplivo.emitBatch = function (json) {
  var items = JSON.parse(json);
  for (...) { dispatch(item.event, item.payload); }  // handler errors -> console
};
```

- `cuplivo.on('generated', fn)` 先走一次 `events.subscribe`（复用 `plugin_capability_gate.dart:202-205` 的 stub，不再是 `_todo`），批准后才在页面里登记；未授权时返回 rejects，插件可显示原因。每次页面加载一次往返，不在每条事件上问。
- 页面不注册：宿主照样把批次送进 WebView，shim 找不到 handler 就 no-op。**不缓存、不重放**；需要精确状态的插件在启动时读自己的账本。
- 宿主只对 live runtime 调 `view.evaluate`；不新增「先创建运行时」的路径。

**批次**

```dart
// PluginWebClient
await runtime.view.evaluate('__cuplivo.emitBatch(${jsonEncode(jsonEncode(batch))})');
```

一次 `evaluate` 送最多 32 条；JSON 先编码成字符串再作为 JS 字符串字面量嵌入，页面 `JSON.parse`，不让插件内容拼进脚本。

## 4. 排队、节流、失败

- **一次渲染在飞时要排队。** `PluginWebClient.render` 已经用 `_pool.during` 守住运行时不中途回收（`plugin_web_client.dart:88-103`）；事件到达时若该插件有 render 未完成，进 per-plugin FIFO，等 render 的 `finally` 再 flush。绝不从 render 内部并发 `evaluate`。
- 合批：每插件 500 ms 窗口，最多 32 条一次 `evaluate`；同一天几百轮也只有几百条事件，摊到每秒最多 2 次脚本调用。
- 上限：每插件队列 256 条；溢出丢最旧，下一次批次带 `dropped: n`。这是 at-most-once，不补发；token 统计的误差靠插件账本 + 下次全量渲染兜底（目前没有 `usage.query`，见第 5 节的迁移）。
- 发送超时 2 s；超时丢弃该批并记一次失败。连续 2 次失败 → `stop(pluginId)`（和 render 超时同一种“杀运行时”处理），不再重试；下一次 render 会重建页面。
- 生成路径**不等**这些：`PluginEvents.emitMessage` 保持同步（`plugin_events.dart:60-87`，调用点 `chat_service.dart:4679`），provider 的 listener 用 `unawaited` 做入队/落盘。页面卡死不能拖慢生成结束。
- 插件 handler 抛错：shim `try/catch` 后 `console.error`，不影响同批其它 handler，也不影响宿主。

## 5. 两档与「账本写者」：token-ratio 先吃到

**顺序：`cpl-token-ratio` 第一，`cpl-personal-track` 第二。**

- `cpl-token-ratio` 已经声明 `events`+`usage`+`storage`，也有 `data/ledger/**` 的 union 同步规则（`assets/plugins/builtin/cpl-token-ratio/plugin.json:17-23,35-48`）；它是唯一现成、能当天验证的消费者。
- 它的页脚今天读宿主写的 `ledger/<day>.sum.json`（`main.js:58-70`），而宿主在 `PluginProvider._recordUsage` 里代写账本（`plugin_provider.dart:328-342`、`plugin_usage_ledger.dart:57-79`）。

**A4.1（已批，代码本次落地）**：通道 + 基础档 + `cpl-token-ratio` 注册 `cuplivo.on('generated', ...)`。宿主**继续**写 `plugin_usage_ledger`（`PluginUsageLedger` 不变）；插件只把这一轮的数字并进当前渲染的内存（`pending`，与宿主 `.sum.json` 的 `count` 对齐去重），**不落盘**。页脚由 `PluginProvider.generatedRevision` 驱动在下一帧重画，不等 30 s 定时器。

**A4.2（推后）**：插件自己写账本、宿主停写——但现在「只投 live runtime」意味着插件未加载时事件会丢，自己写账本反而缺段。先要有「没有运行时也不丢」的 append-only 收件箱（插件加载时 drain），再谈 A4.2。`.drafts`/ledger 形状不变，`PluginUsageLedger` 也先不动。

`cpl-personal-track` 目前只有设计稿、没有样例目录（`assets/plugins/builtin` 下没有它）；它作为 A4.2 之后的第二个消费者，用基础档即可（不需要 `chat.read`）。

## 6. 隐私与安装卡

- `events` 仍单独授权，不与 `usage` 合并成一个门；`usage` 的门看数字，`events` 的门看“愿不愿意被推送”。
- 安装卡在能力列表下加一行（l10n，英文占位）：
  - 基础档：**“每次回复结束时，会把这一轮的 token 用量、供应商/模型/助手名称和会话标题发给它；不含消息正文。”**
  - 内容档（同时有 `chat.read`）：**“同时授权读取聊天，因此还会收到这一轮的用户消息与回复正文。”**
- 名称（供应商/模型/助手/会话标题）算标签，基础档就给；这是 U-Usage-3 的既定口径。若哪天认为标题算内容，把它移到内容档，基础档只给 id——但那会破坏面板可读性，不在本轮改。
- `chat.read` 现在的标签仍是“读用量计数”（`plugin_capability_labels.dart:11`，`app_en.arb:28660`）；内容档由安装卡上新增的专门一行说明，标签改名另开一轮，避免把能力语义和文案混在一次提交里。
- 事件本身不落盘、不进同步/备份；落盘是插件自己的 `storage`，沿用其同步规则（`cpl-token-ratio` 的 `data/ledger/**` 已经在 union 规则里）。

## 7. 验收（批准后写码时用）

1. 造一个 events+usage 的假插件，触发一次生成：页面收到一条 `generated`，字段完整，无正文。
2. 同一插件不声明 `usage`：`cuplivo.on` 被拒且理由可读，宿主不投递。
3. 只有 `usage` 没 `events`：不投递。
4. 加 `chat.read`：同一条事件多 `content`，且内容档以外没有这个键。
5. 插件 handler 卡 5 s：生成结束照常返回；2 s 超时后批次丢弃，连续两次后运行时被停。
6. 一次 render 在飞时连发 3 条：FIFO、render 完成后一次 `evaluate` 批次（≤32），顺序不变；不并发。
7. `cpl-token-ratio`：发一条消息后页脚下一帧更新，插件不落盘；宿主账本仍是唯一持久化。
8. 禁用插件/没有 live runtime：不投递，不新建页面。

## 8. 决策（已定）

1. **`chat.read` 的正文**：按 U-Usage-3，内容档可以拿正文；`r45-freeze-contract.md` 的旧“只给计数”已标为被 U-Usage 取代（旧文保留）。
2. **A4.2 的账本写者**：推后。判据是「没有运行时也不丢」的 append-only 收件箱；在那之前宿主继续写账本、插件不落盘。
