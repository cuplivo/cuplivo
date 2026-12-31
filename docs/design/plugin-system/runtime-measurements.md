# 运行时实测：wasd + lua.wasm 在本机（AOT）

> 目的：把「70 ms/dispatch」这个来自试验分支的数字，在本机、当前 SDK 上重新量一遍。
> 探针是一次性的（`.tmp/wasd-spike/`，gitignored），不进主分支。

## 环境

- Dart SDK：随 Flutter 3.47.6 的 3.13.0（`dart compile exe`，AOT）。
- Windows x64；`lua.wasm` 580 957 B（试验分支 `assets/plugins/lua.wasm`）。
- 探针复用同一个 wasm 实例（不 spawn isolate），所以测出的是**不含 isolate 启动**的成本。

## 数字（三次运行一致）

| 阶段 | 耗时 |
| --- | --- |
| `Module` 构建（含 `CoreFeature.exceptionHandling`） | 13–15 ms |
| `instantiateModule` | < 1 ms |
| `_initialize` | < 1 ms |
| 第一次 dispatch（8 行脚本） | 148–155 ms |
| 之后 4 次 dispatch（同一实例） | 平均 ≤150 ms |
| 再加 10 次（累计 15 次） | **退化到 270–300 ms/次** |
| 5 次 dispatch，带 5.7 KB 前置库 | 290 ms/次（与"1 行脚本"同档） |
| 5 次 dispatch，1 行脚本 | 270–300 ms/次 |
| JIT（`dart run`） | **9.4–11.1 s/次** |

## 四条结论

1. **ABI 是对的。** `panel_state` / `list_tools` / `call_tool` 三种 op 都返回预期 JSON，
   导出/导入符号与试验分支记录完全一致（1 个自定义 import + 8 个 WASI 桩）。
2. **预算按 160–200 ms 算，不是 70 ms。** 本机新实例首次 dispatch ≈145 ms，
   加上 isolate 启动与 `Module` 构建（~15 ms），生产路径的单次成本在 160 ms 以上。
   70 ms 那个数字来自另一台机器，不能写进验收标准。
3. **同一实例会退化，新实例不会。** 累计十几次调用后，每次从 ~145 ms 涨到 ~290 ms。
   这反而证明"一次 dispatch 一个 isolate"是对的：它用约 15 ms 的实例化成本，
   换掉了这个退化曲线与跨调用状态。代价要写在预算里。
4. **前置库每次 dispatch 要多付 ≈233 ms。** 我最初写的是反的——那一版测量被"同一实例退化"
   污染了。干净对照（每次一个全新实例）：单行脚本 **143–146 ms**，同一棵树外加 5.3 KB
   前置库 **378–379 ms**。所以"前置库随每次 dispatch 送进去"**不能保留**，见下一节。

## 前置库的真实代价（干净对照）

每次进程只做一次 dispatch（全新实例），各跑两轮：

| 脚本 | 耗时 |
| --- | --- |
| 单行 `panel_state` | **143 / 146 ms** |
| 同一棵树 + 5.3 KB 前置库 | **378 / 379 ms** |

**+233 ms，等于把单次成本翻倍还多。** 原因不是树大小，而是 5.3 KB Lua 源每次都要被
lexer/parser 重新读一遍：`bootstrap.lua` 的 dispatch 每次 `load(script)`，而每次 dispatch
是一个全新的 Lua state。

同一探针按行数扩张（含前置库，全新实例）：

| 行数 | 节点 | 耗时 | 输出 |
| --- | --- | --- | --- |
| 1 | 5 | 416 ms | 174 chars |
| 10 | 41 | 582 ms | 1 291 chars |
| 30 | 121 | 824 ms | 3 873 chars |
| 60 | 241 | 1 222 ms | 7 923 chars |
| 63 | 253 | 1 131 ms | 8 328 chars |
| 85 | 341 | 超限 | 95 chars（超 256 节点 → 整篇变 Callout） |

树本身很便宜（每 40 节点 ≈10–20 ms），贵的是那 5.3 KB 的固定开销。
341 节点那条顺带证明预算兜底有效：超限返回一份可渲染的错误文档，不是崩溃。

## 甲案实测：把序列化器编进内核

不是推演——真的重编了一次内核：

- 构建：`wasi-sdk 25.0` + 试验分支的 Lua 5.4.7 源码，脚本在 `.tmp/lua-kernel/build.ps1`，
  28 个编译单元，产物 **587 092 B**（原版 580 957 B，**+6.1 KB**）。
- 同一棵树（8 节点、含 `Switch` 与 `Button`）：**249 ms**（全新实例）。
  对比：前置库随请求送 **378 / 379 ms**，裸脚本 **143 / 146 ms**。
- 也就是说甲案省掉 **≈130 ms**，把"前置库税"从 233 ms 压到约 100 ms
  （剩下的部分主要是脚本本身变大与序列化计算）。
- 产物同样过真解析器：`invalid: false`，8 条记录，零诊断。

**这条同时证明了内核可重编、配方可复现**——P0 把 `wasi-sdk` 版本、`bridge.c`、
`bootstrap.lua`、`build.ps1` 搬进仓库这件事，有了可执行的样板。

### 甲案内部还有一个小分叉（等 R2d 定了再定）

序列化器里要用到两张小表：**已知组件名**（21 个，用来把未知组件兜底成 `Callout`）
与**交互组件名**（7 个，用来生成 `$state` 声明）。它们放哪：

| | 放宿主，随请求送 | 放内核 |
| --- | --- | --- |
| 每次成本 | 约 400 B，按 44 ms/KB 折算 **≈18 ms** | 0 |
| 加一个组件 | 只改宿主与 catalog | 要重编 `lua.wasm` |
| CI | 不需要 wasi-sdk | **需要** wasi-sdk（或提交产物 + 一条比对测试） |
| 守卫 | 无 | 一条测试断言"内核里的名字表 == `UiCatalog.components.keys`" |

我倾向**放内核**：配方已经在仓库里，重编是一条命令；而 18 ms 是每次刷新都要付的。
代价是 CI 多了 wasi-sdk，或者接受"产物提交、测试比对"的做法。

## 成本模型更正：每次 dispatch 都新建 Lua 状态

读 `bridge.c`：`cuplivo_dispatch` 的每一步是

```c
L = new_state();                                  /* luaL_newstate + 加载 bootstrap */
lua_getglobal(L, "__cuplivo_dispatch"); lua_pcall(L, 1, 1, 0);
lua_close(L);                                     /* 每次调用结束就销毁 */
```

所以**每一次 dispatch 都是一次全新的 Lua 状态**，bootstrap（含序列化器后 17.6 KB）每次都要重新
`luaL_loadbuffer` 并执行。这一条把所有测量统一解释了：

| 测量 | 组成 | 增量 |
| --- | --- | --- |
| 裸脚本 145 ms | 建状态 + 10.6 KB bootstrap（C 侧 `luaL_loadbuffer`） | — |
| 内核序列化器 249 ms | 同上 + 6.15 KB bootstrap | **+104 ms ≈ 15 ms/KB** |
| 前置库随请求 378 ms | 同上 + 5.3 KB 经 JSON 传输再 `load()` | **+233 ms ≈ 44 ms/KB** |

三条结论：

1. **同一个 KB，走 C 侧 `luaL_loadbuffer` 比走请求 JSON 便宜约 3 倍。** 所以前置库不该随请求送——
   进内核（甲）或只加载一次（乙），二选一。
2. **真正的杠杆是"每 dispatch 一次状态创建 + bootstrap 解析"**，它占了那 145 ms 的绝大部分。
   要拿掉它只能让 C 侧持有 `lua_State` 不关闭——**Lua 侧做不到**：我在内核里加了个常驻环境，
   第一次调用之后就被 `lua_close` 抹掉，第二次调用直接报 `request.script is required`（已实测）。
   也就是说乙案不是"Lua 侧多写几行"，而是 **`bridge.c` 的 ABI 改动**（静态 state + 重置策略 +
   错误后自愈）。
3. **甲案不是免费的**：它把 6.15 KB 塞进 bootstrap，于是**每次 dispatch 多付约 104 ms**。
   它省下的是"前置库税"233 → 104，不是省到零。

## 乙案实测（含一次自我更正）

把 `bridge.c` 改成静态持有 `lua_State`（错误后丢弃重建），同一个内核其余不变。

**先说更正**：我一度报"稳态 31 ms"，那是在**前 10 次调用**测的。跑到 200 次才发现曲线不是平的：

| 6 节点树的渲染，连续调用 | 每次耗时 |
| --- | --- |
| 第 1–10 次 | 32–36 ms |
| 第 11–40 次 | 32–37 ms |
| **第 41–50 次** | 45 ms |
| **第 51 次以后** | **92–101 ms，并一直稳定在这里** |

而同一进程里 `ping`（只做一次 JSON 往返、不渲染）**60 次全程 10–11 ms**，完全不平移。
所以退化只发生在"渲染"这条路径上，不在 ABI 往返上。

排查过程（每一步都实测）：

| 猜测 | 实验 | 结果 |
| --- | --- | --- |
| 垃圾回收压力 | 每次调用前 `collectgarbage('collect')` | **无效**，反而更慢（109 ms），且第 20 次就开始退化 |
| 堆被限死 | 在 Lua 里分配 4 MB | **不是**：堆从 1344 KiB 长到 9152 KiB |
| Lua 状态被污染 | `lua_close` 后重建状态（新增 `cuplivo_reset` 导出） | **无效**：重载本身涨到 625 ms，之后仍是 97 ms |
| 提前给堆留空间 | 开机先分配 4 MB 再释放 | **无效**：全程恒定 92–96 ms（不再退化，但也回不到 33 ms） |

结论：**这是 wasm 实例内部的分配器/堆进入的另一个稳定态**，既不是 Lua 状态，也不是 GC；
只有**换一个全新的 wasm 实例**才能回到 33 ms（每次运行开头那几块就是证据）。
它不持续恶化，是一个台阶。

对设计的含义：

- **稳态按节点数算**：2 节点（页脚大小）**≈56 ms**、6 节点 **≈95 ms**；
  快档分别是 ≈21 ms 与 ≈33 ms。台阶出现的时机也不同：2 节点约第 80 次、6 节点约第 50 次。
  粗略模型：快档 ≈ `14 ms + 3 ms × 节点数`，慢档 ≈ `20 ms + 12 ms × 节点数`。
- 对甲案的 249 ms，乙在慢档仍有 2.6–4.4 倍优势，所以选择不变。
- 想回到快档只能**回收 isolate**（重建 wasm 实例，≈220 ms）。每 200 次调用回收一次摊薄约
  1 ms/次；页脚 56 ms 已经可接受，所以这条**做成可配置、默认开但不必激进**。

## 真插件端到端：token-ratio 的页脚

不是玩具树——按作者会写的样子写了 `cpl-token-ratio` 的页脚（约 30 行 Lua），宿主用假数据应答
`usage`，产物喂给真解析器：

```lua
function panel_state()
  local u = cuplivo.usage({ days = 1 })
  local row = {}
  if u.today.peak then row[#row + 1] = { type = 'Badge', text = '峰时', tone = 'warning' } end
  row[#row + 1] = { type = 'Text', text = compact(u.today.tokens) .. ' tok' }
  row[#row + 1] = { type = 'Text', text = string.format('缓存 %d%%', math.floor(u.today.cached_ratio * 100 + 0.5)) }
  row[#row + 1] = { type = 'Text', text = string.format('%s %s', tostring(u.balance.amount), u.balance.currency) }
  return cuplivo.genui({ type = 'Row', gap = 'small', children = row })
end
```

产出：

```
ui 1 catalog "kelivo.native/1"
n1 = Badge(text="峰时", tone="warning")
n2 = Text(text="1.2M tok")
n3 = Text(text="缓存 38%")
n4 = Text(text="42.8 CNY")
root = Row(children=[n1,n2,n3,n4], gap="small")
```

解析器：5 条记录、`invalid: false`、零诊断，`gap="small"` 这种属性名也对。

三件事被证实：**作者写起来没有仪式感**（一个函数、几个表字面量）；**行内组件正好落在 44 px 预算里**；
**`string.format`/`math.floor` 这些标准库在这个沙箱里可用**。

### 同一套模型也能画表格：new-words 的面板

再写一个更复杂的：`cpl-new-words` 的面板（`DataTable` 的嵌套属性 + 表单 + 按钮），
数据从 `cuplivo.store('get', 'words')` 读。

```lua
return cuplivo.genui({
  type = 'Column',
  children = {
    { type = 'Section', title = '生词本', children = {
      { type = 'DataTable', rowKey = 'word',
        columns = { { key = 'word', label = '词' }, { key = 'count', label = '次数' } },
        data = rows },
    } },
    { type = 'Row', gap = 'small', children = {
      { type = 'TextField', id = 'newWord', label = '新词' },
      { type = 'Button', id = 'add', label = '加入', action = { id = 'add' } },
    } },
  },
})
```

产出（真解析器：7 条记录、零诊断）：

```
$newWord: string = ""
n2 = DataTable(columns=[{"key":"word","label":"词"},{"key":"count","label":"次数"}], data=[...], rowKey="word")
n_newWord = TextField(bind=$newWord, label="新词")
n_add = Button(action=Ask(text="add", context={}), label="加入")
```

**这一步抓到一个真 bug**：`data = {}`（首次运行、一条词都没有）被序列化成 `data={}`（对象），
解析器判 `typeMismatch line 3 (n2)`。Lua 分不清空数组与空对象。修法是前置库按属性名判定：
`children / data / columns / options / x / y` 上的空表输出 `[]`。修完两个用例都零诊断。
这条已写进 `pseudocode.md` §4 的第 5 条规则。

## 三条出路（轮 R2d 定）

| 方案 | 每次成本 | 加一个 GenUI 组件要做什么 |
| --- | --- | --- |
| A 序列化器编进 `lua.wasm`，组件名表随请求送（约 300 B） | 实测 **249 ms**（8 节点树，全新实例） | 只改宿主与 catalog，**不重编内核** |
| B 常驻运行时（每插件一个实例，加载一次） | 估算 ≈150 ms 起（未测） | 同 A |
| C 前置库瘦身到 ~1 KB（只覆盖最常用组件） | 估算 ≈190 ms（未测） | 改前置库（宿主资产） |

B 的代价是 `follow-ups.md` §12 的实例退化还没解决，而且失去"每次全新状态"的保证。
A 的代价是要重编一次 `lua.wasm`（只此一次，之后组件演进不再触发）。

- **槽位重算节流从 ≥1 s 改成 ≥2 s**，且只在槽位可见时重算；缓存必须真的命中。
- **一次 dispatch 只做一件事**：渲染与事件合并成一次调用（见 `events-and-refresh.md`）。
- **工具调用 160 ms 可接受**（用户主动触发，聊天本来就有网络延迟）。
- **I10（性能只在 AOT 下成立）保留并加强**：JIT 下 9–11 s 一次，任何功能评判都不能在 debug 下做。
- 新增待查项（`follow-ups.md`）：同一实例的成本退化是否来自内核未 `lua_close` 的泄漏；
  如果将来要做常驻运行时，这条必须先解决。

## 前置库端到端验证（同一次探针）

把 `prelude.lua`（表 → GenUI 源）拼进脚本，经 `lua.wasm` 跑出 DSL，再喂给**仓里真的**
`UiStreamParser`（`protocol/` 层无任何 Flutter 依赖，所以能用 `dart run` 单独调用）。
三轮才通过，三次失败都是真 bug：

| 轮 | 结果 | 原因 |
| --- | --- | --- |
| 1 | `syntax near '$'` | 探针把 `$` 转义了，Lua 源码里出现字面 `$prelude` |
| 2 | `syntax line 11 (root)`、`missingRoot` | 前置库生成了 `root = n1` 别名——**DSL 里 `root` 必须自己是一个组件声明** |
| 3 | `invalid: false`、9 条记录、无诊断 | 修掉别名后通过 |

第 2 轮还顺带修掉两个前置库自身的 bug：`Metric` 的 `value` 被当成交互属性丢掉；
未知组件（`Progress`）没有兜底，现在会变成 `Callout(text="未知组件：Progress")`。

结论：**R2 / R2b 的设计是可执行的**，不是纸面推演。产物：

```
ui 1 catalog "kelivo.native/1"
$showCache: boolean = true
n1 = Text(text="DeepSeek · 1.2M today")
n3 = Badge(text="峰时", tone="warning")
n4 = Metric(label="余额", unit="CNY", value=42.8)
n2 = Row(children=[n3,n4])
n_showCache = Switch(bind=$showCache, label="显示缓存")
n5 = Callout(text="未知组件：Progress", tone="error")
n_apply = Button(action=Ask(text="apply", context={"slot":"sidebar.footer"}), label="应用")
root = Column(children=[n1,n2,n_showCache,n5,n_apply])
```

两个仍然待定的点（写进 `follow-ups.md`）：`Progress` 需要真的加进 catalog；
浮点用 `%.14g` 输出（`42.8` 而不是 `42.799999999999997`），这条要在前置库定型时钉住。

## 能力桥与拒绝路径（同一次探针）

`cuplivo.host_call` 从 Lua 侧看是同步调用（wasd 在异步 import 上挂起再恢复），所以能测：

```lua
cuplivo.store('set', 'k', { n = 7 })
local got = cuplivo.store('get', 'k')
local ok, err = pcall(function() cuplivo.http({ url = 'https://example.com' }) end)
```

探针的宿主只实现了 `store`，其余一律拒绝。结果：

```
{"ok":true,"result":{"content":{"stored":7,"denied":"denied: http"}}}
```

三件事被证实：

1. **同步往返可用**：`store.set` 之后再 `store.get`，表原样回来（`stored = 7`）。
2. **拒绝是可读错误、可被 `pcall` 接住**：插件不会因为一次越权调用崩溃或 trap。
3. **收口点在宿主**：Lua 侧没有能力判断，宿主按 kind 决定给不给——这正是 I4 要的形状。

还没测的：超时杀 isolate（试验分支已证，需要 spawn isolate 的完整路径）、
并发两个插件互不影响。

## 验证总表：哪些是证过的，哪些还只是设计

| 结论 | 状态 | 证据 |
| --- | --- | --- |
| `wasd` 能加载 `lua.wasm`，导入导出与记录一致 | ✅ 本机验 | 探针输出 1 自定义 import + 8 WASI 桩 |
| `dispatch` 三种 op 正确 | ✅ 本机验 | `panel_state` / `list_tools` / `call_tool` 返回预期 JSON |
| 单次 dispatch 真实成本 | ✅ 本机验 | 新实例 ~145 ms；JIT 9–11 s |
| 前置库生成的源能被真解析器接受 | ✅ 本机验 | `invalid:false`，9 条记录，零诊断 |
| 能力拒绝是可读错误、可 `pcall` | ✅ 本机验 | `denied: http` |
| 超时杀 isolate | ⚠️ 试验分支验过，本机未复现 | 需 spawn isolate 的完整路径 |
| 槽位渲染（`GenUiSurface` + 状态回填 + 焦点恢复） | ❌ 未验 | R2c 定的是设计；要一个 widget 测试 |
| 工具进模型 → 审批 → 沙箱执行 | ❌ 未验 | 依赖宿主接线 |
| 同步 family / 仅本机 | ❌ 未验 | R3b 未定 |
| WebView 隔离 | ⚠️ 试验分支验过 | 参数可照抄，本机未复现 |
