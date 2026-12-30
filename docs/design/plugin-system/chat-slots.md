# 会话槽位：`sidebar.footer`、`composer.header`、`composer.footer`

> 插件作者看这一份就够。界面文案在 ARB，本页不维护翻译。
> 范围：#1187 方案 A。能力项仍是 17 个，没有新增 `chat.read`，也没有第 18 个能力。

## 1. 三个位置

| 槽位 | 位置 | 宿主锚点 |
| --- | --- | --- |
| `sidebar.footer` | 左侧栏底部（主侧栏；右侧话题栏不重复挂） | `SideDrawer` 底部，桌面与移动都挂 |
| `composer.header` | 输入框上方 | `ChatInputSection` 的 `Column`，`ChatInputBar` 之前 |
| `composer.footer` | 输入框下方 | `ChatInputBar` 的 `SafeArea` 内 `Column` 末尾 |

三个位置都在 `inputBarKey` 的测量子树里（`composer.*`），因此随输入栏一起计入高度，
选择模式自然隐藏，底部安全区由 `ChatInputBar` 处理。同一个插件在多个位置声明时，
每个位置是独立的 surface，但共用 `PluginRuntimeKey.plugin(id)` 的 **default** runtime：
宿主不按会话、也不按槽位重建 WebView。

贡献这三个槽位要求清单声明 `footer` 能力（既有规则同时要求 `storage`）；
未声明 `footer` 的清单在安装时就不接受这些槽位。

## 2. `render(slot, inputs)` 的 inputs

有当前会话时：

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

## 3. 什么时候重渲染

- **切会话**：`ChatService.currentConversationId` 变化时，挂载点局部通知对应槽位；
  inputs 变化被当作**新 surface**：旧 GenUI 树立即隐藏、旧 controller 释放、
  迟到的旧响应按 epoch 丢弃；同一个 default runtime 仍在，不 `loadDocument`。
- **同一会话的定时刷新、`generated` 事件、`cuplivo.ui.invalidate`**：保留当前
  controller 与输入状态（R2c carry），只重新问一次 `render()`。
- **标题变化**：标题是 inputs 的一部分，变化同样按新 surface 处理。
- **A 生成中切到 B**：A 完成后事件仍归属 A 并写入账本/事件存储；B 的 render
  仍以 B 的 `conversationId` 选择，只显示 B 的值或 No data，切换瞬间不保留 A 的树。
- **生成事件时序**：宿主先写插件账本，再把事件批次送进 live 页面；等该插件所有
  live 页面的 `evaluate` 都结束（成功、失败都算 settled）后才 bump
  `generatedRevision` 并通知槽位。没有 live runtime 时不新建页面、不补发、不 bump。
- 页面的 `cuplivo.on('generated', fn)` 处理器在批次 `evaluate` 里同步/异步地运行；
  宿主可能紧接着触发该槽位的下一次 render。需要精确状态的插件以账本/`storage` 为准。

## 4. 作者主动刷新

```js
await cuplivo.ui.invalidate('sidebar.footer');
```

走现有 `ui` 通道，要求 `footer` 能力，并且 `slot` 必须出现在 `manifest.contributes.slots`
（否则拒绝：`slot "…" is not declared by this plugin`）。

- 只是标脏：宿主在下一帧让对应插件在该槽位的 surface 重渲染，**不重载文档、
  不重建 WebView、不串会话**。没有挂载实例时保留脏标记，下次挂载渲染时生效。
- 同一插件同一槽位 **≥ 2 秒** 才接受一次；窗口内的再次调用 resolve 为 `false`
  （调用本身仍成功，`ok: true`），首次接受 resolve 为 `true`。
- 不同槽位分别计；同一插件在不同页面（例如面板与 footer 共用 default runtime，
  但每个页面有自己的 gate）共享同一节流表。
- 同通道还暴露已存在的 `cuplivo.ui.open_panel()`（无参数，打开插件自己的页面）。
- shim 版本：5。

## 5. 安装授权口径

`footer` 能力在同意卡与详情页写的是：插件可出现在左侧栏底部、输入框上方或下方，
并收到**当前会话的 id 与标题**；不含消息正文。`chat.read` 仍只由需要正文的插件单独申请。
同意卡在 `footer` 能力下列出这句说明。

## 6. 高度预算

`composer.header` / `composer.footer` / `sidebar.footer` 沿用约 **44 px** 的行内预算
（`Text` / `Badge` / `Progress` / `Divider` / `Markdown`）。`Metric` 这类卡片组件
会撑到约 76 px，把消息区压掉；这条不靠校验强制，靠文档与安装卡预览约束。
