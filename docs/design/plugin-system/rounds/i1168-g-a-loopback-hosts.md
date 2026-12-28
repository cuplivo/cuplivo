# #1168 · G-A — 每插件一个回环来源（推荐）

## 起点

`plugin-page-origin` 分支（`d5ac10c69`，基于 `de1499c21`）已经做过一版：**一个** `HttpServer` 绑
`127.0.0.1`，所有插件共用 `/plugins/<id>/…` 这个来源。它解决了原始症状（`data:` 不透明来源里
原生日期选择器打不开），但评审留下四条：

1. `connect-src *` 匹配自己的来源 → 有 `http` 能力的插件可以同源 `fetch` 邻居的 `data/`。
2. 存储 / cookie 的屏蔽是页面里 shim 装的不可配置 getter，`Object.getPrototypeOf(window)` 上一行
   就能拿回真的；shim 不是边界。
3. 回环服务不校验 `Host`（DNS rebinding 可打）；草稿的发布表只在 `dispose` 才清。
4. CSP 里没有任何 `'self'` → 插件自己的相对资源全被拒，而两处文档还说相对 URL 会解析。

根因都是一个：**一个来源服务所有插件**。

## 方案

### 每插件的来源

- **Windows / Android：每插件一个回环地址**（`127.0.0.2`、`127.0.0.3`…）。Windows 已实测四个地址
  都能 bind+connect；Linux（Android）的整个 `127/8` 默认在 lo 上，**但 Android 真机还没试**。
- **macOS / iOS：只有 `127.0.0.1`**（实测资料：stock macOS 的 `lo0` 只有 127.0.0.1，加别名要
  `sudo ifconfig lo0 alias`，App 做不到）。这两个平台改成**每插件一个端口**，并给插件页的
  `InAppWebViewSettings` 设 `incognito: true` —— vendored iOS/macOS 里它直接把
  `configuration.websiteDataStore = WKWebsiteDataStore.nonPersistent()`，一个 WebView 一个
  cookie jar，不与 Harness 的默认 store 共用。同一主机不同端口仍是同一 cookie jar，所以这一条
  必须设，不能省。
- 失败回退：Android 如果 `127.0.0.2` 绑定失败，Android 半边改用 G-B 的 `WebViewAssetLoader`
  （只换 Android，不推翻其余）。

### 四条评审问题怎么关

| 评审条目 | 修法 |
| --- | --- |
| `connect-src *` 读邻居 | 每插件不同主机/端口 → 邻居是**跨来源**，服务端没有 CORS 头，body 读不到。 |
| shim 可绕过 | 不再把 shim 当边界：localStorage 按来源分、cookie 按主机分（Apple 按 nonPersistent store 分）。shim 里那条「存储/ cookie 一律不可用」保留为**产品行为**（持久化只走 `cuplivo.store`），但注释和文档里不再写它是墙。 |
| Host 校验 / 草稿寿命 | 服务端只接受 `Host` 等于自己的 `地址:端口`；页面销毁即撤销发布（`_documents` 有寿命）。 |
| CSP 拒相对资源 | 每插件来源后可以放 `'self'`：`img-src 'self' data:`、`font-src 'self' data:`、`style-src 'self' 'unsafe-inline'`。**`script-src` 仍然只有 hash**（它同时是挡 worker 的那一条：不加 `'self'`，`navigator.serviceWorker.register` 就取不到脚本）。再加 `worker-src 'none'` 把话说明白。 |

## 步骤

1. `plugin-page-origin` rebase 到 `aac1451ca`（#1182 落地后的 master）。
2. `plugin_page_origin.dart`：把「一个 server」换成**每插件一个 listener** + 地址分配（Windows /
   Android 用 `127.0.0.<n>`，超过 254 个插件不可能，忽略）；Apple 用 `127.0.0.1:<port>` 每插件。
   `Host` 校验；发布表在页面销毁时撤销。
3. 插件页的 settings 在 Apple 加 `incognito: true`（Windows/Android 不加）。
4. CSP：按上表加 `'self'` 到 img/font/style，加 `worker-src 'none'`；`script-src` 不动。
5. 改测试与文档（`plugin_web_sandbox.dart` 的注释、`plugin_page_origin.dart` 的两处相对 URL 说明）。
6. 门：`dart analyze`、插件相关测试、真机（Android 至少验一次 `127.0.0.2` 能 bind 并打开页面；
   Windows 日期选择器回归）。

## 代价 / 风险

- **Android 的 `127.0.0.2` 未验证** —— 真机上第一件事就是验它，失败就换 G-B 的 Android 半边。
- Apple 的 `nonPersistent` 是「一个 WebView 一个 store」的前提；需要确认同一个插件两次打开时
  cookie 不互通（我们不承诺 cookie，所以即便不互通也不算回归）。localStorage 在各平台仍被 shim
  屏蔽（产品行为）。
- 每插件一个 listener：插件数量少（1–3），可接受；端口/地址在进程内固定到退出。
- 每次启动端口可能变（Apple 来源变 → 无状态；反正没有要留的存储）。
