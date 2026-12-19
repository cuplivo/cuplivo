# 运行时：Lua+WASM 还是 WebView+JS

## 先看数

`test/perf/plugin_dispatch_bench.dart`，`flutter test`（JIT、debug），三个插件同一个内核：

| 场景 | 每个插件首次 | 稳态每次 |
|---|---|---|
| 一行文本（`return cuplivo.genui({type='Text',text='x'})`） | 28.8 s | **1.99 s** |
| 页脚两行（Lua 里循环 200 次再画） | 24.5 s | **3.22 s** |
| 页脚 + 一次 `store` 读写 | 24.6 s | **5.79 s** |

读法：

- **稳态成本与插件做了什么几乎无关**。空插件 2.0 s，加了 200 次循环的 3.2 s，多了两次 store 往返的 5.8 s。差距全在"跨边界的次数"，不在计算量。
- **首次成本是每个插件一次的模块解析**：`_WasmKernel.compile` 在每个运行时里 `Module(...)` 一次 590 KB 的 wasm，24 s 起步。三个插件 = 一分多钟。
- 这是 debug/JIT；release 用 AOT 编解释器本身，可能快几倍，但快不了两个数量级——2 s 的边界开销结构上来自"用 Dart 解释 wasm，wasm 里再跑一个 Lua 解释器"。

对照用户的三条抱怨：

1. **64 KiB 硬限制** —— 这是 `bridge.c:87` 的 `static char g_host_resp[65536]`，我们自己写的常量，改成 1 MiB 就是重编一次（工具链已在手，哈希有钉）。`PluginDataStore` 的 60 KiB 跟着它走。**这条不是架构问题，是一行。**
2. **性能** —— 上面那张表。**这条是架构问题，且优化不到能用的程度**：能摊薄首次成本（模块复用、单实例多 Lua 状态），摊不薄每次 2 s。
3. **AI 对 Lua 的熟悉度** —— 相对问题。JS 更好，但真正卡开发的是 1 和 2：写得出来也跑不动。
4. **构建路径长** —— wasi-sdk + clang + 28 个 TU。但这是**维护者**的成本（改内核时），不是插件作者的成本（作者只写 .lua，零构建）。WebView 方案里插件作者也是交 .js 文件，零构建；这条两边一样，且我们的路径已经跑通并钉了哈希。

## 五个问题

**1. WebView 能不能在后台跑 JS、不显示？**
能。Flutter 里 WebView 必须在 widget 树中，但可以 `Offstage` / 零尺寸，JS 照常执行；Android 上它本来就在独立的 renderer 进程。要注意的不是"能不能"，而是**它不是你的线程**：JS 跑在平台 WebView 的线程/进程里，与 Dart 只有异步消息，没有同步调用（现在 Lua 也只有异步 rpc，这点不变）。

**2. 能显著提升性能吗？**
能，而且提升的正是现在最贵的那一层：V8/JSC 是 JIT，直接执行 JS；现在是 Dart 解释 wasm、wasm 里再解释 Lua。但**不是免费的**：每次宿主调用变成一条平台通道 + 两次 JSON 序列化（现在也是两次 JSON，但没有通道）。聊天式插件（每条记录都 `store` 一次）需要批处理，否则通道开销会变成新的 2 s。

**3. 能不能一个 WebView 里跑多个插件、靠命名空间隔离？**
技术上能：`<iframe sandbox="allow-scripts">` 给每个插件一个不透明源，碰不到父文档、读不到宿主存储，只能 `postMessage`。但这是**我反对的一点**：
- 一个插件 `while(true)`，你**无法中断**——没有 isolate 可杀。只能销毁整个 WebView，连带打死其它插件（现在每个插件一个 isolate，超时杀得干净，还有测试钉着）。
- 一个插件 OOM，整棵 iframe 树一起完。
- 所以要么"一插件一 WebView"（内存几十 MB/个），要么"共享但失去韧性"。这是这套方案最硬的取舍，不是命名空间能不能隔的问题。

**4. 能不能加桥接？**
能，成熟路线：`addJavaScriptChannel` / `addJavaScriptHandler`，双向异步。仓库里已经有 `webview_flutter`、`flutter_inappwebview`（android/ios/macos/windows）、`webview_windows`。**Linux 没有。**

**5. Linux 上不支持 WebView，是绝对的吗？**
不是绝对，但每种补救都贵：
- CEF（`webview_cef` 一类）：随包带 Chromium，体积 +100 MB 量级；
- 自己写 WebKitGTK 的 platform channel：等于长期维护一个平台插件；
- **保留 Lua 作为 Linux 的兜底**：零额外成本，代价是 Linux 上插件能力分叉。

## 我的判断

推翻的是**运行时**，不是这套插件系统。清单、能力门控、GenUI、槽位、存储、同步、安装/更新、模型角色——这些都不认识 Lua，是这一年真正值钱的部分，换运行时它们一行不用改（清单里 `runtime` 字段已经在，现在只是被钉成 `'lua'`）。

所以：**JS 为主，Lua 退成兜底**。有 WebView 的平台（Android/iOS/macOS/Windows）跑 JS；Linux 与无 WebView 环境继续跑 Lua（能力受限但可用）。两个已发布样例按 JS 重写，Lua 那份保留给 Linux。

不选"推翻全部"的原因：把那 1.5 万行有测试的宿主面推倒重来，换来的只是"能跑得动"，而它本来就能跑得动——慢的那一层是运行时。

不选"留 Lua 继续优化"的原因：优化能救首次 24 s（模块复用），救不了每次 2 s（每次跨边界都要走一遍解释器）。页脚按节拍刷新、面板打开即渲染，这个量级没有可用性可言。
