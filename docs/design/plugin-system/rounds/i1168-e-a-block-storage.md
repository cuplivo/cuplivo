# #1168 · E-A — 插件页面没有浏览器存储（保持 6.5.0 的事实）

## 新情况

插件页面从「不透明来源的 `data:` 文档」换成了 `http://127.0.0.1:<端口>/plugins/<id>/…`
（探针真机通过，`e9c3cb13d`）。真实来源带来一个副作用：**这个来源下有 `localStorage`、
`sessionStorage`、`indexedDB`、`caches`**，而所有插件页面共享同一个来源 —— 于是：

- 6.5.0 里插件页面**没有任何浏览器存储**（不透明来源不分配）；
- 换来源之后，**每个插件都有，而且互相看得见**（同源同库）：A 写的键，B 能读、能覆盖。
- `storage` 能力（`PluginCapabilities.storage`）指的是 `cuplivo.store` ——
  `<plugin>/data/` 下的 JSON 文档（`plugin_capability_gate.dart:354`），而且 web bridge
  的注释明确写着它**故意没有存储**（`plugin_web_bridge.dart:20`）。

也就是说：不给任何能力的前提下，换来源**悄悄多给了一份没有名字、没有隔离、没有上限的存储**。

## 提议

在注入的 shim 里把它们关掉，恢复到「插件页没有浏览器存储」这件事，插件要持久化就用
`cuplivo.store`（它本来就是为此存在的，并且天然按插件目录隔离）。

```
// plugin_web_bridge.dart 的 shim，页面前
for (final name of ['localStorage', 'sessionStorage', 'indexedDB', 'caches']) {
  Object.defineProperty(window, name, {configurable: false, get: () => undefined});
}
// navigator.storage 同理
```

- 用 `undefined` 而不是抛异常：`if (window.localStorage)` 这类能力探测会自然走「没有」分支，
  不会把页面炸掉；真的直接调用 `localStorage.getItem` 的脚本会拿到 TypeError —— 那本来就是
  它没有的能力。
- 好处：跨插件偷看这条路**根本不存在**，不需要靠 CSP 兜；也不需要为「谁的键」写前缀规则、
  驱逐策略、卸载时清理。
- 代价：一个插件如果正好在这次升级前已经写过 `localStorage`（只有探针版本，未发布），
  内容会读不到。发布版本从来没有这个能力，所以对用户是零影响。

## 测试

- shim 之后页面里 `window.localStorage` / `sessionStorage` / `indexedDB` / `caches` 都是 `undefined`；
  访问后页面其余功能仍正常（`cuplivo.store`、事件、宿主调用）。
- 一条反向断言：把 defineProperty 那段删掉，页面能读到 `localStorage`（证明断言不是空跑）。
- `cuplivo.store` 的既有测试不动（那是另一套存储，不经过浏览器）。
