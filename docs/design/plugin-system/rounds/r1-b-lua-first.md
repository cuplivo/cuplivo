# 方案 B｜接口先行：先证明闭环，WASM 做第二个后端

> R1 唯一的区别是**第一个后端**。两案共用同一个 `PluginSandbox` 接口、同一套能力 JSON、
> 同一份插件写法（`plugin.json` + Lua 源码），所以选择可逆——换后端不换插件。

## 用户会看到什么

装插件、用插件的体验两案完全一样。

| | 方案 B |
| --- | --- |
| 安装包体积 | 每个原生平台约 **+0.6 MB**（Lua 预编译库） |
| 首次构建 | 同样需要网络：build hook 下载预编译库（校验 sha256） |
| 插件死循环 | `interrupt()` 可跨 isolate 触发，能停；`memoryLimit` 是构造参数，**可直接调** |

## 实际要落的东西

1. 先定 `PluginSandbox` 接口（启动、发请求、超时、杀、销毁），再写第一个实现：
   `lua_dart`（MIT，verified publisher，Lua 5.5.1 参考实现）。
   - native 走 `dart:ffi`，**web 走同一份 C 编译的 WASM**；
   - `LuaState.newState(memoryLimit: 64MB)` 是宿主旋钮；
   - `interrupt()` / `LuaInterruptHandle` 跨 isolate 可杀；
   - `openLibs(sandbox: true)` 去掉 `os.execute/exit/getenv/remove/rename`、`dofile/loadfile`。
2. 插件源码仍是 Lua 文本，由宿主 `load()` 进沙箱；能力仍是 JSON 请求/响应。
3. WASM 后端（方案 A 的 `lua.wasm` + `wasm_run`）作为**第二个实现**接在同一个接口后面，
   哪天真要「插件自带 wasm」再启用。

## 代价

- **native 没有宿主内存隔离**：Lua 本身内存安全，我们不加载任何 C 模块，所以威胁面主要是
  FFI 绑定自身的缺陷；一个绑定 bug 可以打崩 App，而 WASM 方案下打不崩。
- **不是字面意义的「Lua in WASM」**：WASM 只在 web 成立，native 是 FFI。
  issue 原文那句「把 Lua 的灵活性和 WASM 的沙箱隔离都抓住」，在 native 上只兑现了前一半，
  后一半靠 memoryLimit + interrupt + 去掉 os 库来近似。
- **Lua 5.5**：参考实现版本比 Lua in WASM 常见的 5.4 新，插件语法差异很小但存在。
- **将来接 WASM 后端仍要付方案 A 的全部代价**（体积、构建钩子、fuel 差异），只是推迟。
- 构建钩子照样要网络（`kiln` + `code_assets` 下载预编译库）。

## 适合

把「这一版能不能用」放在「沙箱是不是真的」之前：P1 的一周里能跑通
「装插件 → 页脚出现额度条 → 右键查词 → 插件工具被 AI 调用」，
并且这些东西在换后端时一行插件代码都不用改。

## 不做

- 不承诺 native 内存隔离（写进目标书的不变量 I2 要相应降级为「逻辑隔离」）。
- 不在 v1 支持插件自带 wasm。
- 不为了统一语义去编译一份自定义 Lua。
