# 会话槽位：`sidebar.footer`、`composer.header`、`composer.footer`

> 插件作者看这一份就够。界面文案在 ARB，本页不维护翻译。
> 范围：#1187 方案 A。能力项仍是 17 个，没有新增 `chat.read`，也没有第 18 个能力。

## 1. 三个位置

| 槽位 | 位置 | 宿主锚点 |
| --- | --- | --- |
| `sidebar.footer` | 左侧栏底部（主侧栏；右侧话题栏不重复挂） | `SideDrawer` 底部，桌面与移动都挂 |
| `composer.header` | 输入框上方 | `ChatInputSection` 的 `Column`，`ChatInputBar` 之前 |
| `composer.footer` | 输入框下方 | `ChatInputBar` 的 `SafeArea` 内 `Column` 末尾 |

测量与多选行为按位置不同：

- `composer.header` / `composer.footer` 在 `inputBarKey` 的测量子树里，随输入栏一起计入
  `inputBarHeight`，消息底部留白、导航按钮与编辑遮罩自动联动；底部安全区由
  `ChatInputBar` 的 `SafeArea` 处理。消息多选时输入栏整块被选择操作条替换，这两个槽位
  随之隐藏。
- `sidebar.footer` 在 `SideDrawer` 自己的底部列里（桌面列末尾 / 移动布局 footer），**不在**
  `inputBarKey` 里，也不计入 `inputBarHeight`；底部安全区由 `SideDrawer` 的 `SafeArea`
  处理。多选时保持现状：移动端底部由选择操作条替换（隐藏 footer），桌面端 footer 仍留在
  主侧栏底部（与选择操作条/用户条并存）。

同一个插件在多个位置声明时，每个位置是独立的 surface，但共用
`PluginRuntimeKey.plugin(id)` 的 **default** runtime：宿主不按会话、也不按槽位重建 WebView。

贡献这三个槽位要求清单声明 `footer` 能力（既有规则同时要求 `storage`）；
未声明 `footer` 的清单在安装时就不接受这些槽位。

### 槽位作用域：`scope`

`contributes.slots[]` 可声明可选的 `"scope": "conversation" | "global"`（缺省
`conversation`；其他值在清单校验时被拒绝）。

- `conversation`（默认）：贡献依赖当前会话，收到 `{conversationId,
  conversationTitle}`（无会话时省略），切会话或标题变化按**新 surface** 处理。
- `global`：贡献不依赖当前会话。宿主**不传** `conversationId` /
  `conversationTitle`；切会话时 inputs 不变，`PluginSlotView` 不 reload、不
  dispose、不显示 loading，controller、JS runtime 与定时器状态全部保留。它只在
  定时刷新、`generated` 事件或 `cuplivo.ui.invalidate` 时重画。
- scope 只影响会话槽位；非会话槽位（如 `selection.actions`）本来就不收会话键，
  行为不变。

## 2. `render(slot, inputs)` 的 inputs

`conversation` 作用域的会话槽位，有当前会话时：

```json
{"conversationId": "c-…", "conversationTitle": "周报草稿"}
```

无当前会话时**省略这两个键**（不是空串）：

```json
{}
```

- `conversationId` 是当前显示会话的稳定 id，也是生成事件和插件账本里的同一个 id；
  草稿与临时会话的 id 同样非空。
- `conversationTitle` 是当前标题，仅作标签。
- 这两个键**不会**出现在 `cuplivo.context()` 里；默认 runtime / footer 的
  `context()` 仍是 `{}`。`context()` 的会话字段只属于带 `callId` 的工具页。
- inputs 只有这两个键。宿主不传消息正文、消息条数或用量；需要正文要另外拿
  `chat.read`，需要历史状态从自己的 `storage` / 宿主账本读。
- 非会话槽位（如 `settings.section`）不附加这两个键。
- `global` 作用域的会话槽位同样不附加这两个键：无论是否有当前会话，它收到的都是
  `{}`（除非挂载点另有自己的 inputs）。

## 3. 什么时候重渲染

- **切会话（`conversation` scope）**：`ChatService.currentConversationId` 变化时，
  挂载点局部通知对应槽位；inputs 变化被当作**新 surface**：旧 GenUI 树立即隐藏、
  旧 controller 释放、迟到的旧响应按 epoch 丢弃；同一个 default runtime 仍在，
  不 `loadDocument`。
- **切会话（`global` scope）**：inputs 不变，不 reload、不 dispose、不显示 loading；
  controller 与页面状态跨会话保留。随后的定时刷新、`generated` 事件或显式
  `cuplivo.ui.invalidate` 仍会重画它。
- **同一会话的定时刷新、`generated` 事件、`cuplivo.ui.invalidate`**：保留当前
  controller 与输入状态（R2c carry），只重新问一次 `render()`。
- **标题变化**：标题是 inputs 的一部分，变化同样按新 surface 处理。
- **A 生成中切到 B**：A 完成后事件仍归属 A 并写入账本/事件存储；B 的 render
  仍以 B 的 `conversationId` 选择，只显示 B 的值或 No data，切换瞬间不保留 A 的树。
- **生成事件时序**：宿主先写插件账本，再把事件批次送进 live 页面；等该插件所有
  live 页面的 `evaluate` 都结束（成功、失败都算 settled）后才 bump
  该插件的槽位 revision（per-plugin generated 计数 + 该插件+槽位 invalidate 计数；
  全局 `generatedRevision` 仅保留作兼容计数）并通知槽位。没有 live runtime 时不新建
  页面、不补发、不 bump。
- **独立交付与有界等待**：每个插件的交付各自完成后单独 bump/通知，不等待其它
  插件；每个插件有自己的 `slotRevision`，一个插件的交付不会移动其它插件的槽位
  revision。render 路径的 `ready` 与 `evaluate` 都有超时（runtime 的 `timeout`，真实
  引擎单次 `evaluate` 5 s），超时后该 key 的渲染计数一定回落并继续 flush 事件
  队列；首次加载的 `catalog.read`/`mountView`/`documentFor`/`runtime.load`
  也有同一个 `timeout`（页面首次加载失败会清理 view 并报可读错误）。一个卡死页面
  不能冻结其它插件或其它会话的刷新；超时后才完成的挂载也会被 unmount/dispose，
  不会被重新遗留为无人持有的引擎。creator 草稿的整段加载与最终 render 共用同一个
  deadline，迟到的 draft mount 同样会被清理（有重试加入该挂载时由重试正常收尾）。
- **账本写入失败**：某个插件这一轮的账本 append 失败时，该插件不收到这条事件（宿主
  记录日志），因此不会出现「有事件、账本 summary 却没有这一轮」的分裂；其他插件照常。
  收到事件即代表该插件的账本 summary 已包含这一轮。
- 页面的 `cuplivo.on('generated', fn)` 处理器在批次 `evaluate` 里被**同步调用**，
  宿主**不等待**它返回的 Promise：`evaluate` 结束时只保证处理器的同步部分已执行。
  如果处理器在 `await` 之后才更新状态（例如 `await cuplivo.store('set', …)`），
  完成异步工作后必须自己调用 `cuplivo.ui.invalidate(slot)` 来请求重画：

  ```js
  cuplivo.on('generated', async function (event) {
    await cuplivo.store('set', 'last-event', event);
    await cuplivo.ui.invalidate('sidebar.footer'); // 异步更新完成后再请求重画
  });
  ```

  槽位 revision 的 bump 同样只等待 `evaluate`，不等待 async handler 的
  Promise；需要精确状态的插件以账本/`storage` 为准。

## 4. 作者主动刷新

```js
await cuplivo.ui.invalidate('sidebar.footer');
```

走现有 `ui` 通道，要求 `footer` 能力，并且 `slot` 必须出现在 `manifest.contributes.slots`
（否则拒绝：`slot "…" is not declared by this plugin`）。只接受三个有宿主重渲染消费者的
会话槽位（`sidebar.footer` / `composer.header` / `composer.footer`）；其它已声明槽位
（如 `selection.actions`）会返回可读错误，不会假装标脏成功。

- 只是标脏：宿主在下一帧让对应插件在该槽位的 surface 重渲染，**不重载文档、
  不重建 WebView、不串会话**。没有挂载实例时保留脏标记，下次挂载渲染时生效。
  已挂载但被全屏面板/其它路由遮住的槽位仍会随 revision 重渲染（当前不做可见性裁剪）；
  未挂载的槽位没有实例可算，revision 留在 provider。
- 同一插件同一槽位 **≥ 2 秒** 才接受一次；窗口内的再次调用 resolve 为 `false`
  （调用本身仍成功，`ok: true`），首次接受 resolve 为 `true`。
- 不同槽位分别计；同一插件在不同页面（例如面板与 footer 共用 default runtime，
  但每个页面有自己的 gate）共享同一节流表。
- 同通道还暴露 `cuplivo.ui.open_panel()`（无参数）。只有宿主在当前表面提供了真正的
  页面 opener（例如选中文字动作设置的 opener）才 resolve `true`；没有 opener 或 opener
  拒绝时返回可读的 `ok:false` 错误（`no panel opener …`），不会假成功。
- 插件必须真的能打开页面（`manifest.ui` 非空，即声明了合法的 `panel` 或 `workspace`）；
  没有页面的插件调用 `open_panel()` 会得到 `plugin … has no page to open`。
- 选中文字动作的 opener 只在该动作的弹层/对话框显示期间存在：弹层关闭（含异常
  退出）时清除，并且只接受本次动作的插件 id（其它插件调用返回 `false`）。同一插件的
  其它 surface 若在弹层打开期间调用 `open_panel()`，仍共享这个进程级 opener——这是
  当前已知边界；弹层关闭后它就不存在。
- shim 版本：5。

## 5. 安装授权口径

`footer` 能力在同意卡、`plugin_install` 审批卡与插件详情页都写明：插件可出现在左侧栏
底部、输入框上方或下方，并收到**当前会话的 id 与标题**；不含消息正文。`chat.read`
仍只由需要正文的插件单独申请。三处共用同一句 `pluginConsentFooter` 文案。
这里的数据披露只适用于 `conversation` 作用域的会话槽位；声明 `global` 的贡献不接收
`conversationId` / `conversationTitle`，也不会因切会话而重画。

## 6. 高度预算

`composer.header` / `composer.footer` / `sidebar.footer` 沿用约 **44 px** 的行内预算
（`Text` / `Badge` / `Progress` / `Divider` / `Markdown`）。`Metric` 这类卡片组件
会撑到约 76 px，把消息区压掉；这条不靠校验强制，靠文档与安装卡预览约束。
