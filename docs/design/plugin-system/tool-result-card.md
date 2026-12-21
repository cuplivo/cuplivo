# 工具结果卡片（A11）

插件工具可以在**调用还没结束**时，在步骤下面挂一个入口，点开插件自己的页面；
结果落地后入口不再留在时间线里，而是移到该步骤的详情页（点一下步骤就能看到），
所以仍然只差一次点击。入口只在工具声明了 `card` 时出现；普通工具保持原样。

## 声明

```json
"tools": [{
  "name": "new_game",
  "description": "Start a black-and-white game.",
  "parameters": {},
  "card": {
    "title": "黑白棋",
    "subtitle": "轮到你",
    "open": "side-panel"
  },
  "page": "ui/index.html"
}]
```

- `card` 可选；缺省时步骤不画入口，详情页也不加这一行。
- `card.title` 必填，是入口的文案；`card.subtitle` 可选。
- `card.open` 目前只接受 `"side-panel"`。手机由宿主映射成全屏路由，插件不另立第三种打开方式。
- `page` 必填且必须是插件目录内的页面路径。`card` 存在但缺 `page`（或为空）→ 清单错误，插件不安装。
- 同类错误：`card` 不是对象、`title` 为空、`open` 不是 `side-panel`。

## 结果数据

入口打开的是插件自己的页面。页面需要的棋局、比分、AI 对战说话等，必须由**工具结果**
返回，例如：

```json
{
  "black": 34,
  "white": 30,
  "turn": "black",
  "line": "这局我先占角，别客气。"
}
```

宿主只做三件事：取字段、排版、把入口绑定到这次 `callId`。
**宿主不计算黑/白数量，不拼对局文案，不改轮到谁**；任何在宿主里现算的展示数字都算越界。
`line` 也是工具返回的字段，不是宿主写的。

## 页面上下文

页面用 `cuplivo.context()` 读取这次结果，返回：

```json
{
  "conversationId": "c1",
  "conversationTitle": "周末下棋",
  "anchor": {"callId": "call-42", "messageIndex": 12},
  "params": {"black": 34, "white": 30, "turn": "black", "line": "这步我压住了你的右翼。"},
  "locale": "zh-Hans"
}
```

- `params` 就是工具结果的 JSON 原文，宿主不裁剪、不加工。
- `conversationTitle` 是标签，不是聊天正文；本能力不提供消息正文。
- `messageIndex` 是宿主从会话消息列表里查到的 1-based 序号；查不到时 `anchor` 里不放这个字段，入口标题回退“工具调用”。
- 页面只读；这一版不提供落子或其他写操作。

## 实例与生命周期


- 一个 `callId` 一个页面实例：`plugin:<pluginId>:<callId>`。同一插件多次调用互不共享 runtime。
- 工具结果被折叠、被历史分页移出构建窗口：卡片可以不在，页面不因此释放；关闭侧栏 tab/全屏页才释放。
- 删除所属消息时，宿主按 `callId` 关闭对应页面。
- 入口只打开/聚焦页面，不写回对话；写回是另一个能力，不在本轮。
