# 事件与刷新：前后台通信契约

> issue 第 8 条要的「前后台通信、刷新、事件捕获接口」。
> 这份是设计文档（不是轮次），批准时随 R4/R5 一起过目。
>
> **2026-12-31（#1187）更新**：§3/§4/§6 已按当前实现改写。早期“事件与
> `slot.render` 合并成一次 dispatch”“事件内 self-invalidate 合并进同一轮”的设计
> 已被取代：现在是 per-runtime FIFO 合批 + 独立 `evaluate` + revision 驱动的重渲染。
> 当前实现只有 `generated` 一条事件；§2 其余事件名仍是后续设计。

## 1. 一条硬约束决定了整套设计

常驻运行时下，一次 dispatch 的稳态成本 ≈95 ms（6 节点，本机 AOT 实测；冷启动 ≈220 ms）。即便如此也
**绝不能一个事件一次 dispatch**：
一个会话里连发三条消息，就是 210 ms 的纯开销，还要乘上插件数。

结论：**事件攒批，随下一次 dispatch 一起送**；槽位渲染与事件处理共用同一次调用。

## 2. 事件白名单

清单里 `capabilities.events: ["message.appended", …]`；没列出的事件一律不投递。

| 事件 | 载荷 | 谁要 |
| --- | --- | --- |
| `message.appended` | `{conversationId, messageId, role, tokens?}` | token-ratio、new-words |
| `message.edited` | `{conversationId, messageId}` | new-words |
| `generation.started` | `{conversationId}` | qqbot、personal-track |
| `generation.finished` | `{conversationId, usage:{input,output,cached}}` | token-ratio |
| `conversation.opened` | `{conversationId}` | token-ratio、personal-track |
| `conversation.deleted` | `{conversationId}` | token-ratio |
| `app.foreground` / `app.background` | `{}` | personal-track（计时） |
| `tick` | `{everySec}` | token-ratio（前台刷新） |

**载荷里没有正文**。要读内容必须另有 `chat.read`，且走单独的 host_call ——
事件是"发生了什么"，不是"内容是什么"。

## 3. 合并与投递

宿主为每个 live runtime 维护一个 FIFO 事件队列：

- `generated` 事件进入该插件每个 live instance 的队列；每 500 ms（`eventFlushDelay`）
  合批一次，一次 `evaluate('__cuplivo.emitBatch(json)')` 最多 32 条（`eventBatchLimit`），
  每队列上限 256 条（`eventQueueLimit`），溢出丢最旧并在该批带 `dropped` 计数。
  被丢弃事件的 waiter 要等**丢弃之后取出的下一批** `evaluate` 完成后才 settle
  （丢弃发生在某批已在飞期间时，那一批完成不会提前 settle）；页面被
  forget/dispose 时兜底 settle。
  **不按事件种类合并，也不把事件与 slot render 合并成一次 dispatch**：事件批次和
  `render()` 是两条独立的 `evaluate`。
- 某个 runtime 有 render 在飞时队列等待，render 的 finally 再触发 flush。
- 投递 `evaluate` 超时 2 s（`eventTimeout`）；连续两次失败停止该插件 runtime，不重试；
  没有 live runtime 时丢弃事件，不新建页面。
- 入队与账本写入由 `PluginProvider._recordUsage` 异步完成，不阻塞生成结束；每个插件
  的交付独立 settle、独立 bump/通知。

**处理器语义**：`__cuplivo.emitBatch` 同步调用每个 `cuplivo.on` 处理器，**不 await
其返回的 Promise**。`evaluate` 完成只保证处理器的同步部分已执行；async handler 在
`await` 之后更新状态时，完成后必须调用 `cuplivo.ui.invalidate(slot)` 请求重画。

## 4. 刷新：插件说"该重画了"

```js
await cuplivo.ui.invalidate("sidebar.footer")   // 只是标记，不触发渲染
```

宿主收到后**不立刻重算**，而是标记该槽位为脏，在下一帧按节流合并：

- 同一插件的同一槽位，**≥2 s** 才重算一次；
- `slot` 必须在该插件的 `manifest.contributes.slots` 中，否则拒绝；`ui` 通道需要 `footer` 能力；
- 事件与 `invalidate` 是两条独立路径：事件走 `emitBatch` 的独立 `evaluate`；
  `invalidate` 只 bump 该插件+槽位的 revision，由 `PluginSlotView` 单独重问一次
  `render()`。两者不会合并成同一轮，事件 handler 内触发 `invalidate` 也会产生第二次
  render；async handler 必须在异步工作完成后自行调用 `invalidate`。
- 槽位不在树上（未挂载、或所在页被关掉）时没有实例可重算：revision 保留在 provider，
  下次挂载时再渲染。**已挂载但被全屏面板或其它路由遮住的槽位仍会随 revision/事件
  重渲染**（当前不做可见性裁剪，不承诺“隐藏时不重算”）。

实现口径（#1187）：`invalidate` 只 bump 该插件+槽位的 revision，对应 `PluginSlotView` 在下一帧
重问一次 `render()`；不重载文档、不重建 WebView。`generated` 事件则要等批次 `evaluate`
真正结束（成功或失败）后才 bump 该插件的 revision 并通知槽位。render 的 `ready`/`evaluate`
有界超时，超时释放该页面的渲染计数并继续 flush 队列；每个插件的事件交付独立通知，
一个卡死页面不会阻塞其它插件。
`scope: "global"` 的会话槽位不因切会话重画（inputs 不变，不复用 conversation keys）；
它仍由定时刷新、`generated` 事件与 `cuplivo.ui.invalidate` 驱动。首次加载/acquire
同样受 `timeout` 约束（`catalog.read`/`mountView`/`documentFor`/`runtime.load`）；
超时后晚到的挂载同样会被 unmount/dispose（不会留下无人持有的页面引擎）。

这就是 DSH 那类"每个槽位各自轮询"的反面：**推、合批、按插件隔离**。

## 5. 顺序与丢失

- 同一插件内事件**保序**（FIFO）；跨插件无关。
- 语义是 **at-most-once**：宁可丢一条"消息已追加"，也不要为它补一次 160 ms 的调用。
  需要精确状态的插件应该在 `on_tick` 或下一次渲染里读一次全量（`usage.summary`）。
- **账本写入失败**：宿主先写插件账本再投递；某个插件的 append 失败时只记录日志，该插件
  不收这条事件（其他插件照常），避免事件与 summary 分裂。
- 投递失败（插件崩溃/超时）**不重试**；下一次事件到来时自然恢复。

## 6. 失败模式

| 情形 | 期望 |
| --- | --- |
| 插件没订阅某事件 | 不投递，宿主不付任何成本 |
| 事件队列满 | 丢最旧 + `dropped: n`，不报错 |
| 投递期间插件超时 | 该批事件丢失；连续两次失败后停止该插件 runtime，不重试 |
| 插件在事件里 invalidate 自己 | 独立路径，产生第二次 render；async handler 必须在异步工作完成后调用 invalidate |
| 槽位未挂载 / 页面已关闭 | 无实例可算，revision 保留到下次挂载；已挂载但被遮住的槽位仍会重渲染 |
| 应用进入后台 | 停 `tick` 与事件投递；`app.background` 是最后一条 |

## 7. 与 `background` 能力的关系

`background` 能力现在只表示"允许宿主在前台按 `refresh.visibleEverySec` 调 `on_tick`"。
真后台刷新是 `follow-ups.md` §4 的事，措辞上不承诺"应用关着也跑"。
