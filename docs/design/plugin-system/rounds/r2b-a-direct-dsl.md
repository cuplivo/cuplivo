# 方案一｜Lua 直接产出 GenUI 源

> 修订轮：方向已定 **B（统一到消息 GenUI）**。本轮只定**Lua 那边怎么产**。
> 上一轮我把"输入框/表单/滑块在槽位里没意义"写成了 B 的代价——**那句是错的**，本页 §4 更正。

## 用户会看到什么

页脚、面板里是 GenUI 组件：`Metric`、`Badge`、`Chart`、`DataTable`、`Switch`、`Slider`……
与消息里的卡片同一套渲染器、同一套主题细节。

输入控件**不是摆设**：页脚里放一个开关，用户拨动，界面立刻响应（本地状态），
再按旁边的按钮，插件就在 `Ask` 里收到这一组输入值。

## 实际要落的东西

1. **插件返回一个字符串**：首行 `ui 1 catalog "kelivo.native/1"`，余下是组件声明。
2. **宿主零转换**：`UiStreamParser().update(src, closed: true)` → 校验 → `GenUiSurface`。
   这条路已经在画廊里跑通（脱离消息渲染任意静态源）。
3. **给 GenUI 加一个 `Progress` 组件**（页脚的进度条需要）。
   加法是安全的：`UiCatalog.version` 不变，旧消息里的源照旧解析。
4. **一个 Lua 侧的转义助手**：`cuplivo.json.encode(value)` 产出的就是 DSL 认的 JSON 字面量，
   所以 `string.format('%s', cuplivo.json.encode(text))` 天然安全。
5. **`Ask` 映射**：按钮的 `Ask(text=<动作 id>, context=<参数>)`；
   宿主 `onAsk` 把 `read.inputs` 一起交给插件。

示例（插件作者写的）：

```lua
function render_footer(ctx)
  local u = cuplivo.usage.summary({ days = 1 })
  return string.format([[
ui 1 catalog "kelivo.native/1"
root = Column(children=[line, bar])
line = Row(children=[usage, season])
usage = Text(text=%s)
season = Badge(text=%s, tone="warning")
bar = Progress(label="缓存命中", value=%.2f)
]], cuplivo.json.encode('DeepSeek · ' .. fmt(u.total)),
     cuplivo.json.encode(season_label()), u.cacheHitRatio or 0)
end
```

## 4. 输入控件与回调（回答你的问题）

**能回调，而且不用改渲染器**；但要分开两类控件说。

- **v1 就有**：输入是本地状态（开关一拨立刻动），用户按按钮时 `Ask` 把整组输入值
  （`read.inputs`）一起交给插件。所以页脚里"开关 + 应用"这种玩法**今天就能做**，零协议改动。
  上一轮说"表单在槽位里没意义"是错的——它的意义是"攒一组值，一次提交"。
- **要"一拨就生效"**：给 catalog 加一个 `onChange` 动作（开关 / 选择 / 滑块松手时触发），
  宿主转成一次插件调用，插件回一份新文档。代价是明确的：
  每次回调 = 一次 dispatch（AOT 下 ≈70 ms）+ 一次重渲染，而重渲染会丢焦点——
  所以**文本输入永远不在每次按键回调**，只对离散控件开，并且节流（≥300 ms）。
- 结论：v1 不做 `onChange`，但 seam 已经留好——`Ask` 携带输入值的形状不变，
  以后加它只是多一个动作分支，不用动插件作者已经写的东西。

## 代价

- **Lua 里拼字符串**：小页脚还行，一旦有嵌套与条件分支就难读；唯一命名要自己保证不重复。
- **错误信息指向 DSL 行号**：好处是行号就是插件作者写的行；坏处是他要理解 DSL 的语法，
  而不只是"我传了个表"。
- 大树的生成会很难看（`string.format` 套 `table.concat`），这是本方案最实际的痛点。
- 仍然要加 `Progress`；仍然要处理"重渲染后输入值丢失"（用稳定的 surface owner 保住状态）。

## 适合

插件界面普遍很小、作者愿意读一遍 GenUI 的那份组件表；宿主侧一行转换代码都不想多。

## 不做

- 不做树 → DSL 的转换（那是方案二）。
- 不在 v1 做"每次输入变化都回调 Lua"。
