# #1168 · F-A — 每个插件一个回环地址（`127.0.0.<n>`）

## 为什么必须换

评审用一行代码推翻了上一轮的「关掉浏览器存储」：

```js
Object.getOwnPropertyDescriptor(Object.getPrototypeOf(window), 'localStorage').get.call(window)
```

shim 只是给 `window` 装了一个自己的不可配置 getter；WebIDL 的真实访问器在**原型**上，
拿原型上的 getter 用真实 receiver 调用就能拿回真对象。cookie、`BroadcastChannel`、
`navigator.locks` 全都一样。同一个 shim 在引擎上装不上的时候，`catch` 还是空的。
**页面里的 shim 不是边界，它只是便利。**

同一个根因还带来另外两条：

- `connect-src *`（声明了 `http` 能力）会匹配**自己的来源**，于是 A 插件能 `fetch` 到
  `/plugins/B/data/…` 并读到 body（同源，不需要 CORS）。
- `img-src data:` / `script-src` 只有 hash，所以插件自己的相对资源一律被拒，
  而 `plugin_page_origin.dart:43-45` 的注释还在承诺「相对 URL 会在插件自己的路径下解析」。

一句话：**一个来源服务所有插件，就不可能同时是「可读自己资源」和「读不到别人」的。**

## 提议

每个插件一个**自己的回环地址**，而不是共享 `127.0.0.1`：

```
插件 A: http://127.0.0.2:<port>/   ← 自己的 listener
插件 B: http://127.0.0.3:<port>/   ← 自己的 listener
```

本机实测（Windows，2026-12-22）：`127.0.0.1`、`127.0.0.2`、`127.0.0.3`、`127.1.2.3`
**都能 bind + connect**。Linux/Android 的内核把整个 `127/8` 当回环，不需要额外加地址；
Darwin 同理。

为什么这比端口隔离强：**cookie 不看端口**。同一主机不同端口仍是同一个 cookie jar ——
而 Android 的 `CookieManager` 是进程全局的，插件页与 Harness 的 `127.0.0.1` WebUI 同主机。
换地址才真正换主机。

换来三件事，正好对上评审的三条：

| 评审项 | 换地址之后 |
| --- | --- |
| `connect-src *` 读到邻居的文件 | 跨来源 → 没有 CORS 头 → **读不到**（请求可能发出，body 不可读） |
| shim 可被绕过 | 不再需要它当边界：`localStorage` 按来源分、cookie 按主机分，天然隔离 |
| 相对资源被 CSP 拒 | `'self'` 现在**只指这一个插件**，可以放行 `img-src 'self' data:`、`font-src 'self' data:`、`style-src 'self' 'unsafe-inline'`，脚本仍走 hash（`script-src` 不放 `'self'` 就仍能挡 worker） |

## 顺手必须修的两条（与来源方案无关）

1. **`Host` 校验**：DNS rebinding 可以让一个网页把自己的域名解析到 `127.0.0.<n>` 再来请求。
   服务端必须拒绝 `Host` 不等于自己那对 `地址:端口` 的请求。
2. **发布表要有寿命**：今天 `_documents` 只在 `dispose` 清，草稿渲染过一次就整进程可读。
   面板关闭/页面销毁时撤销发布。

## 代价

- 同一插件同时最多一个 listener，插件数量少（本机 1–3 个），可接受。
- 端口每次启动都变 → 来源也变 → 浏览器存储按来源分，等于每次重启清空。
  这不是损失：插件从来没有被承诺过浏览器存储，持久化走 `cuplivo.store`（按插件目录、可同步、可备份）。
- cookie 按主机不变（端口无关），所以地址稳定时 cookie 还在；我们不打算给插件 cookie 能力。
- 需要一份「地址分配」逻辑：进程内为每个插件 id 分配一个 `127.0.0.<n>`，用完回收；
  失败时（某些平台拒绝非 .1 地址）**降级到端口隔离并记录日志**，同时保留 shim 作为产品规则、不再声称它是边界。
