# 插件系统：核心伪代码（v3，GenUI 方向）

> 这是**形状**，不是最终代码。目的：把数据流、不变量、失败模式摆在一页上。
> 与目标书 `architecture.md` 配套。轮次结论见 `rounds/decisions.md`：
> 沙箱 = `wasd` + `lua.wasm`；界面 = 统一到消息 GenUI；作者写表，前置库生成 DSL。

## 1. 一次 dispatch 的完整路径

```
UI 线程                     PluginRuntimeHost（每插件一个 actor）      isolate（常驻）              Lua
  │ 需要 sidebar.footer            │                                    │                        │
  │──────────────────────────────>│ 已有运行中的 actor？                │                        │
  │                               │  否 → spawn + init 一次（≈220 ms） │                        │
  │                               │      ────────────────────────────>│ _initialize             │
  │                               │                                    │ load(bootstrap+prelude)│
  │                               │  是 → 排队（同一插件串行）           │                        │
  │                               │──── {op:'slot.render'} ───────────>│ render_footer(ctx)      │
  │                               │<── host_call(kind,payload) ────────│ 读 usage / store        │
  │                               │──── 结果 ─────────────────────────>│                        │
  │                               │<── DSL 源 ─────────────────────────│ 序列化器在核心里         │
  │<── GenUI 源 ──────────────────│                                    │ 状态保留，不关闭         │
  │ 解析 → 校验 → GenUiNode        │                                    │                        │
```

**常驻**（轮 2d 改判）：每个插件一个 isolate + 一个 Lua state，加载一次。
首次 ≈220 ms，稳态 **≈95 ms（6 节点）**（前 50 次约 33 ms）（本机 AOT 实测）。
生命周期：空闲 5 分钟回收、进后台回收、禁用/卸载立即杀、**超时也杀但下次调用重建**。

所以：一次 dispatch 只做一件事，槽位结果**缓存**，只在 `invalidate` 或宿主事件时重算；
缓存与节流仍然重要（省的是 ≈95 ms × 频率）。

## 2. ABI / 请求信封（常驻后：脚本只送一次）

```
加载: {"v":1,"op":"load","plugin_id":"…","script":"<prelude + main.lua>","config":{…}}
调用: {"v":1,"op":"slot.render|action.invoke|call_tool|on_tick","config":{…}, …}
响应: {"ok":true,"result":…} | {"ok":false,"error":"…"}
插件→宿主: cuplivo.host_call({"kind":"…","payload":{…}})
```

`script` **只在 `load` 时出现**；之后的调用不再带源码，也不再解析。加载时内核把
`bootstrap`（含序列化器）与 `prelude + main.lua` 各解析一次。
**作者规则**：`main.lua` 顶层只定义函数与常量，不做工作；顶层内存里的东西会在两次调用之间保留。

## 3. Lua 侧：作者写表

```lua
function render_footer(ctx)
  local u = cuplivo.usage.summary({ days = 1 })
  return {
    type = 'Column',
    children = {
      { type = 'Row', children = {
        { type = 'Text', text = 'DeepSeek · ' .. fmt(u.total) },
        { type = 'Badge', text = season_label(), tone = 'warning' },
      }},
      { type = 'Progress', label = '缓存命中', value = u.cacheHitRatio or 0 },
      { type = 'Switch', id = 'showCache', label = '显示缓存', value = true },
      { type = 'Button', id = 'apply', label = '应用',
        action = { id = 'apply', payload = { slot = 'sidebar.footer' } } },
    },
  }
end
```

`type` 就是 GenUI 的组件名（`Column`/`Row`/`Text`/`Metric`/`Badge`/`Progress`/
`Chart`/`DataTable`/`Switch`/`Slider`/`Select`/`Button`/`Form`/`Markdown`/`Divider`/`Callout`…）。

## 4. 前置库：表 → GenUI 源

前置库是**宿主资产**（`assets/plugins/prelude.lua`），与 `main.lua` 拼一起送进沙箱，
首行写 `-- cpl-prelude 1` 供版本协商。它做五件事：

```
to_genui(tree) ->
  1. 校验 type 在 catalog 内；未知类型 → 生成一个 Callout 错误节点（不整篇失败）
  2. 分配节点名：交互组件优先用作者给的 id；否则用路径派生 n_3_1（稳定）
  3. 交互组件额外生成状态声明：$<id>: <type> = <默认值>，并给组件 bind=$<id>
  4. 字符串一律 json.encode 转义（DSL 认 JSON 字面量）
  5. **空表按属性名判数组**：`children / data / columns / options / x / y` 上的 `{}` 输出 `[]`，
     其余输出 `{}`。Lua 分不清空数组和空对象，而"首次运行没有数据"是最常见的路径——
     实测过：不判的话 `DataTable(data={})` 会被解析器判 `typeMismatch`。
  6. 预算：深度 ≤16、节点 ≤256、源 ≤256 KiB；超了 error("genui_budget: …")
```

**为什么在 Lua 而不在 Dart**：加一个 GenUI 组件只改宿主与前缀库，`lua.wasm` 不用重编、
ABI 不用升版。代价是每次 dispatch 多解析几 KB Lua 源，要量。

## 5. 槽位渲染

```dart
Widget buildSlot(Slot slot) {
  final owners = catalog.enabled.where((p) => p.manifest.slots.contains(slot));
  if (owners.isEmpty) return const SizedBox.shrink();
  return Column(mainAxisSize: MainAxisSize.min,
    children: [for (final p in owners) PluginSlotView(plugin: p, slot: slot)]);
}
```

**两种外壳**（读组件源码确定，决定槽位能不能压到 44 px）：

```dart
// 控制器：纯内存，不接持久化、不需要 ChatMessage（已核：构造函数只要 owner + readOnly）
final c = UiSurfaceController(
  owner: UiSurfaceOwner(revisionId: 'plugin:<id>:<slot>', surfaceKey: 'root'),
);

// 条状槽位（sidebar.footer / composer.header / composer.footer / sidebar.*）：不套卡片、不画标题
GenUiThemeScope(
  child: GenUiInteractionHost(
    surface: c,
    onAsk: (intent) => slotHost.onAsk(slot, intent),
    child: GenUiNode(controller: c, id: 'root'),
  ),
)

// 页面槽位（panel.page / settings.section）：套现成的卡片与标题
GenUiSurface(controller: c, title: …, showHeader: true, onAsk: …)
```

`GenUiSurface` 自带卡片边距与标题栏（`Metric` 那种卡片本身还有 12 px 内边距），
放进页脚就会变成 76 px；`GenUiNode` 是裸节点树，所以条状槽位用它。

`PluginSlotView` 的状态机：

```
初始 ──dispatch(slot.render)──> 源字符串 ──> 解析/校验 ──> GenUiSurface
  │                                          │
  │                                          ├─ invalidate / 宿主事件 → 重算（同槽位节流 ≥1s）
  │                                          └─ 用户点 Ask → action.invoke → 新源
  └─ 超时/校验失败/崩溃 → 错误态（一行小字 + 重试/停用），不白屏
```

重渲染时（R2c 定 A 时）：
1. 记下 `controller.state.inputs` 与当前焦点输入 id；
2. `updateSource(新源, closed: true, generation: complete)`；
3. `setInputs(旧值, token: controller.token)`（新源里已删掉的忽略）；
4. 下一帧 `requestFocus(旧焦点 id)`。

surface owner 用 `plugin:<id>:<slot>`，所以同一插件在页脚与面板的输入互不串。

## 6. 能力收口：一张表

```dart
final class HostOperation {
  const HostOperation(this.name, this.capability, this.handler, {this.limit});
  final String name;            // 'http' 'store' 'providers.list' 'usage.summary' …
  final String capability;      // 'http' 'storage' 'providers' 'usage' …
  final Future<Object?> Function(HostCallContext, Map<String, Object?> args) handler;
  final int? limit;             // 响应字节上限
}

Future<Map<String, Object?>> hostCall(String pluginId, String kind, Object? payload) async {
  final rec = catalog.byId(pluginId);
  final op  = HostOperations.byName[kind];
  if (rec == null || !rec.enabled)            return _err('disabled');
  if (op == null)                             return _err('unknown_op', kind);
  if (!rec.grants.contains(op.capability))    return _err('denied', op.capability);
  final args = op.validate(payload);
  if (args == null)                           return _err('bad_args', kind);
  try   { return _ok(await op.handler(rec.context, args)); }
  catch (e) { log(rec.id, e); return _err('host_error', '$e'); }
}
```

webview 的 `workspaceCall` 与 Lua 的 `host_call` **都走这一张表**（试验分支的两套 switch 合一）。

## 7. 工具桥（继承）

```
manifest.tools[i] ──> 发布名 plg__<id>__<tool>，description 前置 "[plugin: <name>]"
                     call: if (approval) permission.authorize(...)   // 现有审批门
                           dispatch({op:'call_tool', name, args}, timeout: 20s)
```

失败一律变成工具错误（`plugin_timeout` / `plugin_trapped` / `plugin_error`），聊天不中断。

## 8. 数据（继承 `PluginDataStore`）

```
<appData>/plugins/<id>/
  plugin.json  main.lua  ui/index.html
  data/   *.json|*.txt|*.md|*.csv     ≤1 MiB/文件，≤512 文件
```

原子写、按 store 串行、路径安全；写入带 `{"v":1,"body":…}`；
读到不认识的版本 → 只读 + 日志，不覆盖（I8）。卸载默认保留 `data/`。

## 9. 失败模式清单

| 情形 | 期望 |
| --- | --- |
| 死循环 | 20 s 超时，`Isolate.kill`，工具回 `plugin_timeout`，界面不卡 |
| trap / OOM | `plugin_trapped`，下次调用可重启 |
| 前置库生成的 DSL 非法 | 渲染错误态，错误含插件 id 与 DSL 行号 |
| 表里有未知组件名 | 该节点渲染成 Callout，其余照常 |
| 未授权能力 | `denied`，插件可 `pcall` |
| 未声明 `http` 的主机 / 重定向出白名单 | 拒绝，不发请求 |
| KV 超 5 MB / 单文件超 1 MiB | `quota_exceeded`，旧值不变 |
| 重渲染时输入值丢失 | **不允许**：R2c-A 的 `setInputs` 回填要覆盖这条 |
| 调试构建 | 允许慢；不得据此判定功能失败（I10） |
