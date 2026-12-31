# 冻结评审｜清单与槽位契约

> 这是**一次**评审，替代原来分开的两轮（清单扩能力、槽位契约）。
> 两份详版仍在：[`r4-manifest-capabilities.md`](r4-manifest-capabilities.md)、
> [`r5-slot-contract.md`](r5-slot-contract.md)。本页只列**要你点头的那几条**。

## 一、清单：在试验分支的形状上扩，不换形状

保留：`schema / id / name / version / api / runtime / entry / icon / ui / capabilities /
backgroundIntervalSeconds / http / tools / settings`，以及安装时一次的严格校验、能力加载时冻结。

**新增三个字段**：

```json
"contributes": {
  "slots": [
    { "slot": "sidebar.footer", "refresh": { "visibleEverySec": 60 } },
    { "slot": "selection.actions", "actions": [{ "id": "lookup", "title": {"zh": "查词"}, "icon": "book" }] },
    { "slot": "panel.page", "title": { "zh": "生词本" } }
  ]
},
"prompt": [{ "id": "creator-mode", "text": "…" }],
"theme": { "boldColor": "#7aa2f7", "bubblePadding": 12 }
```

- 动作表**静态声明**在清单里，菜单不用叫醒插件就能组装；
- `refresh` 取代现在"解析了却没人读"的 `panelVisibleEverySec`；
- **`runtime` 只接受 `lua`**（试验分支拒绝 `wasm` 却每次都在跑 `lua.wasm`，收掉这个自相矛盾）。

**能力从 10 个扩到 16 个**（新增 6 个，每个都有强制点）：

| 能力 | 强制点 | 谁要 |
| --- | --- | --- |
| `chat.read` | 读到本轮正文与逐条用量（仅在内容档事件里出现）。早先口径“只给计数与用量，不给正文”保留为决策历史，**本轮由 U-Usage 取代** | cpl-token-ratio、cpl-new-words |
| `chat.write` | 拦截每次过同一钩子，可拒可改写 | cpl-qqbot |
| `events` | 白名单事件名，未列出的不投递 | 全部 |
| `notify` | 走现有 `NotificationService` | cpl-personal-track |
| `secrets` | 只回 `{has:true}`，值永不进 Lua | cpl-token-ratio |
| `theme` | 白名单 token 名 + 类型范围校验 | cpl-abyss |

授权：**安装时一次**（人话分组、可逐项关），运行期不弹窗；工具调用沿用现有逐次审批卡；
升级新增能力**重新询问**。命名：`cpl-` 留给内置/官方，第三方用点号（`ds.hu.*` 不用改）。

## 二、槽位：11 个、三种形状、有高度预算

| 槽位 | 形状 | 锚点现状 |
| --- | --- | --- |
| `sidebar.footer` / `composer.header` / `composer.footer` | GenUI 源 | 侧栏底部、输入框上方/下方（后两者共用一个测量子树）；三者都要求 `footer` 能力 |
| `chat.message.actions` | 动作列表 | 两套字面量 sheet + 封闭枚举 |
| `selection.actions` | 动作列表 | `AppSelectionArea` 四份平台按钮表 |
| `composer.actions` | 动作列表 | `_buildResponsiveLeftActions` 已有列表 |
| `sidebar.header` | GenUI 源或动作 | 侧栏 `Column` 字面量 |
| `settings.section` | GenUI 源 | 一个设置页要 4–6 处登记 |
| `panel.page` | GenUI 源 / Web 页 | 试验分支已有面板页 |
| `workspace` | Web 页 | 试验分支已有隔离 WebView |
| `chat.webview` | Web 页 | `kelivo-web` 渲染路径已有 |
| `theme.tokens` | 键值表 | 主题在一个闭包里拼装 |

**高度预算是硬的**（读代码算的）：`Text`≈23、`Badge`≈24、`Progress`≈28，
而 `Metric` 是卡片 **≈76**。所以页脚只能用行内组件；这条靠文档与安装卡预览，不靠校验强制。

失效是**推**不是轮询：`invalidate` 打脏标记、同插件同槽位 ≥2 s 才重算（当前不做可见性
裁剪：已挂载但被遮住的槽位仍会重渲染；未挂载的 revision 保留到下次挂载）。仅三个
会话槽位有宿主重渲染消费者；会话槽位见 [`../chat-slots.md`](../chat-slots.md)。

## 三、要你点头的两件事

1. 清单只加这三个字段、槽位冻结为这 11 个、三种返回形状，可以吗？
2. 能力表一次开到底（16 个，9 个示例全能落地），还是先砍掉 `chat.write` 与 `theme`（14 个，少 2 个示例）？

页脚 44 px 不单独问：它是"页脚只能放行内组件"的直接后果，U3 的两张图就是按这个高度画的，
你在那一轮看着实物决定就行。
