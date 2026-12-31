# 事件与刷新：前后台通信契约

> issue 第 8 条要的「前后台通信、刷新、事件捕获接口」。
> 这份是设计文档（不是轮次），批准时随 R4/R5 一起过目。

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

宿主维护每插件一个有界事件队列（上限 32 条）：

```
投递（下一次 dispatch 时）:
  events = queue.drain(max: 16)          // 先进先出
  dispatch({op: 'slot.render' | 'on_event' | 'on_tick',
            events: events,              // 与业务请求同一次调用
            ...})
```

- **按种类合并**：同一 `kind` 且同 `conversationId` 的连续事件只保留最后一条
  （`message.appended` 除外——它带计数，合并成 `{kind:'message.appended', count:3}`）。
- **溢出丢弃最旧**：队列满了丢最旧的，并在下一次投递里带 `dropped: n`，
  插件可以据此决定是否做一次全量重算。
- **禁用即停**：插件停用后队列清空，不再攒。

## 4. 刷新：插件说"该重画了"

```js
await cuplivo.ui.invalidate("sidebar.footer")   // 只是标记，不触发渲染
```

宿主收到后**不立刻重算**，而是标记该槽位为脏，在下一帧按节流合并：

- 同一插件的同一槽位，**≥2 s** 才重算一次；
- `slot` 必须在该插件的 `manifest.contributes.slots` 中，否则拒绝；`ui` 通道需要 `footer` 能力；
- 同时有事件要投递时，合并成一次 dispatch（`op: 'slot.render'` + `events`）；
- 槽位不可见（不在屏幕上、或所在页被关掉）时**不重算**，只保留脏标记。

实现口径（#1187）：`invalidate` 只 bump 该插件+槽位的 revision，对应 `PluginSlotView` 在下一帧
重问一次 `render()`；不重载文档、不重建 WebView。`generated` 事件则要等批次 `evaluate`
真正结束（成功或失败）后才 bump 全局 revision 并通知槽位。render 的 `ready`/`evaluate`
有界超时，超时释放该页面的渲染计数并继续 flush 队列；每个插件的事件交付独立通知，
一个卡死页面不会阻塞其它插件。
`scope: "global"` 的会话槽位不因切会话重画（inputs 不变，不复用 conversation keys）；
它仍由定时刷新、`generated` 事件与 `cuplivo.ui.invalidate` 驱动。

这就是 DSH 那类"每个槽位各自轮询"的反面：**推、合并、按可见性裁剪**。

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
| 投递期间插件超时 | 该批事件丢失，插件进入"已停止"，不重试 |
| 插件在事件里 invalidate 自己 | 合并进同一轮，不产生第二次调用 |
| 槽位不可见 | 不重算，脏标记保留 |
| 应用进入后台 | 停 `tick` 与事件投递；`app.background` 是最后一条 |

## 7. 与 `background` 能力的关系

`background` 能力现在只表示"允许宿主在前台按 `refresh.visibleEverySec` 调 `on_tick`"。
真后台刷新是 `follow-ups.md` §4 的事，措辞上不承诺"应用关着也跑"。
