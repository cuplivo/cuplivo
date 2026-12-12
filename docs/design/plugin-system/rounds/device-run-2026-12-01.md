# 设备验证：页脚跑通了（2026-12-01）

## 实测输出

用户在 Windows 上自己构建 release 版并安装 `cpl-hello`、`cpl-token-ratio` 后，
对话页脚显示两行：

```
Hello from a plugin · drawn 2 times
今日 0 tokens · 谷价 · 10h 3m 后切换
```

## 这两行各自证明了什么

| 证据 | 证明了 |
|---|---|
| 两行都出现 | 文档合成、CSP（内联脚本按哈希放行）、JS 求值、桥往返、GenUI 文本解析、Flutter 渲染，整条链路通 |
| `drawn 2 times` | `cuplivo.store` 的 `get`/`set` 各走了一次宿主门控，并且真的落盘读回——不是渲染时的临时状态 |
| `谷价 · 10h 3m 后切换` | `cuplivo.clock` 的北京时间字段被 JS 正确消费，倒计时算法在真引擎上跑出合理结果 |
| 没有"界面首行格式无效" | 宿主补 header 的规则生效 |
| 没有"插件出错" | 能力门控放行了声明过的能力，未声明的调用没有发生 |

## 性能

用户报告"性能达标"，但**具体数字没有记录**。要进 `u-runtime-webview.md` 的那张表，
需要跑一次：

```
flutter test integration_test/plugin_web_render_test.dart -d windows
```

它会打印 `plugin-web | first … ms | steady median … ms (…–…, n=10)`。
在那之前，任何"比 Lua 快多少"的说法都是没有测量支撑的。

## Android（次日 00:05–00:28，模拟器 API 36）

三个集成测试全绿，真引擎、真 WebView：

```
plugin-web   | first 2756 ms | steady median 31 ms (21–41, n=10)
plugin-sandbox | {fetch: blocked, websocket: blocked, fileRead: blocked,
                  navigation: blocked, inlineScript: blocked, dataImage: allowed}
plugin-panel | before="loads=1" after="loads=1"
```

引擎自己的 console 还给了沙箱第二份证词：

```
Refused to connect to 'file:///C:/Windows/win.ini' because it violates "connect-src 'none'"
Refused to execute inline script because it violates "script-src 'sha256-…' 'sha256-…'"
```

**第一次 Android 运行是失败的**（`__cuplivo is not defined`）：宿主给
`InAppWebView` 传了 `initialUrlRequest: about:blank`，那份空文档的 `onLoadStop`
把"就绪"提前完成了，渲染跑在空文档上。修法是结构性的——不再要初始 URL，
`ready` 在 `loadDocument` 里重新武装，所以应答它的加载只能是它自己的。

## Android 上的界面（次日 01:0x，第二台模拟器）

第一台 AVD 的窗口状态是坏的：`dumpsys window` 里我们的窗口
`shown=false / mShownAlpha=0.0 / mDrawState=HAS_DRAWN` —— Flutter 画完了，WindowManager
始终没把这块表面显示出来。对照组（把 `PluginWebHost` 从树上摘掉）同样黑屏，所以与插件无关。
换一台新模拟器后界面完全正常。

在第二台模拟器上走完了整条路：

| 步骤 | 观察到的 |
|---|---|
| 抽屉 → 工具 → 插件 | 插件页显示"已安装"与三个内置样例：你好 / 生词本 / 用量与峰谷 |
| 安装"你好" | 授权卡：`cpl-hello`、"出现在页脚"、"保存自己的数据"、"权限可随时停用，数据可单独删除" |
| 确认安装 → 回对话 | 页脚：`Hello from a plugin · drawn 1 times` |

顺带发现两件事：

- 页脚一度报 `plugin pages need a mounted host`。原因是装在模拟器上的 APK 正是对照组
  那个（`PluginWebHost` 被摘掉的构建），宿主确实不在树上，报错完全正确。
- 一台旧安装 `dev.cuplivo.sample`（Lua 时代留下的）显示为"有问题 · runtime must be js"。
  这是"不做迁移"策略的预期表现，不是缺陷。

## 仍然没验证的

- **面板**：本轮刚把面板改成"同一份页面换位置"，用户那次构建里还没有这个改动。
- **沙箱真的挡住了什么**：CSP 是否拦住了 `fetch`、导航是否真的被 CANCEL —
  页脚跑通只证明"该放行的放行了"，没证明"该拦的拦住了"。要验这个，需要一个
  故意联网、故意跳转的插件。
- **iOS / macOS**：没有跑过；Android 已在模拟器上验过三个集成测试。
