# #1168 · G-B — 虚拟主机 / asset loader（无 socket）

## 起点

与 G-A 相同：`plugin-page-origin` 分支（`d5ac10c69`）的共享 `127.0.0.1` 来源被评审打回四条
（`connect-src *` 读邻居、shim 可绕过、无 Host 校验、CSP 拒自己的相对资源）。

不同点：**不开 socket**，用平台已有的「把 URL 交给宿主、宿主给字节」的钩子。

## 方案

### Android — `WebViewAssetLoader`（vendored 里已经有）

- `InAppWebViewSettings.webViewAssetLoader` 已由 `flutter_inappwebview_android` 的
  `WebViewAssetLoaderExt` 实现（`domain`、`httpAllowed`、`pathHandlers`；
  `InternalStoragePathHandler` 指向插件目录，目录在 `getFilesDir()` 之下 —— 插件根正是
  `getApplicationSupportDirectory()`）。
- 每插件一个 `domain`（如 `<id>.assets.cuplivo.invalid`）+ `/plugins/<id>/` 前缀的 path handler
  → 一个插件一个来源，**不需要 socket**。
- 合成文档（shim + 页面 + CSP）用一个临时文件或自定义 path handler 提供。

### Windows — `shouldInterceptRequest`

- `flutter_inappwebview_windows` 的 `in_app_webview.cpp` 已经把 WebView2 的
  `WebResourceRequested` 接到 Dart 的 `shouldInterceptRequest`；`useShouldInterceptRequest: true`
  + Dart 回调按 URL 读文件、回 `WebResourceResponse`（带字节）。
- 每插件一个 host（`https://<id>....`）→ 也是独立来源，无 socket。
- 代价：每个子资源一次 native→Dart 回调；插件页多为单文件内联脚本，量不大，可测。

### macOS / iOS — 还是回环（没有虚拟主机）

- 和 G-A 一样：`127.0.0.1` 每插件一个端口 + `incognito: true` 的 nonPersistent data store。

## 四条评审问题怎么关

- 每插件独立来源 → `connect-src *` 是跨来源、无 CORS body 读不到；shim 不再当边界；
- **没有 socket** → 没有 Host / DNS rebinding / 端口生命周期问题（草稿表仍要有寿命）；
- CSP 可以放 `'self'`（img/font/style），`script-src` 保持只有 hash（挡 worker）。

## 代价

- **新写一整条加载路径**：Android 的 asset loader 设置、Windows 的 Dart 拦截回调、文档组分发，
  和现有 `plugin_page_origin.dart` 的 HttpServer 是两套（后者删掉）。比 G-A 大。
- Windows 的每个资源一次 Dart↔native 往返；Android asset loader 的 path handler 细节要验。
- Apple 仍然只能用回环。
- 两个平台钩子行为（`shouldInterceptRequest` 的响应、不存在的路径、mime）要分别实测。
