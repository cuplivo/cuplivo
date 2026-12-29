# connect-src 的通配符，各自放开到哪一步

## 你问的那件事，逐个说清

CSP 里 `connect-src` 管的是这些出口：`fetch()`、`XMLHttpRequest`、`WebSocket`、
`EventSource`、`sendBeacon()`、`<a ping>`。它只接受三类值：主机源、scheme 源、`'self'`。
通配符就在这三类里面：

| 写法 | 放开到哪 | 不放开什么 |
|---|---|---|
| `connect-src *` | 任意主机，**http / https / ws / wss** 四种 scheme | `file:`、`data:`、`blob:`（`*` 只匹配网络 scheme） |
| `connect-src https:` | 任意主机，**仅 https** | 明文 http、ws、本机 `http://127.0.0.1:1234` 这类本地服务 |
| `connect-src *.example.com` | `example.com` 的**子域** | ⚠️ **`example.com` 本身不匹配**，要写成 `example.com *.example.com` |
| `connect-src https://api.example.com/v1/*` | 该前缀下的路径 | 只支持**末尾**的 `*`，中间不能通配 |

`'self'` 在这里基本没用：我们的文档是 `loadData` 出来的，脚本又是内联的，
它的 origin 不是你想的那种同源——所以别指望 `'self'`。

## 所以问题变成：`*` 还是 `https:`

你已经选了"页面可以自己联网"。剩下这一个岔路是**要不要连明文 http**：

### B1｜`connect-src *`

- 任意主机，含 `http://`、`ws://`。想让插件连本地服务（LM Studio、Ollama、
  自建网关）的，这条路通。
- 授权卡必须改口径：不能再写"使用网络"，得写明白"**可以访问任意网络地址**"。
  既然 `*` 已经是这个意思，卡片跟着说真话，而不是让用户以为还有约束。

### B2｜`connect-src https:`

- 任意主机，但只走 TLS。明文 http 一律拦掉，包括本机服务。
- 代价：本地服务类插件（连 `http://127.0.0.1:1234`）会静默失败，
  而这类"本地模型"恰恰是这个 app 的用户会干的事。

## 我的建议

**B1。** 理由不是更宽松，是**一致**：你已经决定页面能自己联网，那么
"能连本地 http、不能连本地 http"这条差别，用户无法从授权卡上看出来，
只会变成一类"为什么这个插件在别人那里能用"的报障。
选了 B1，就要接受卡片的措辞一起改——我会在同一个提交里改掉那几句，而不是留着旧文案骗人。

## 另外三件（不需要你拍，都是"更少权限"）

1. **入口脚本内联进文档**，`allowFileAccess` 关掉，插件读不到自己文件夹以外的东西。
2. **导航一律拦掉**，`supportMultipleWindows: false`、`javaScriptCanOpenWindowsAutomatically: false`。
3. **`allowContentAccess` / `geolocationEnabled` 全关**，`allow*FromFileURLs` 全关。

## 还是那句

`*` 到底有没有真的生效、内联脚本会不会被 CSP 拦掉，只有在真机上看过才算数。
我会把设置和 CSP 写成有单测的对象，真机验证和性能复测放在同一次。
