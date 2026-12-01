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

## 仍然没验证的

- **面板**：本轮刚把面板改成"同一份页面换位置"，用户那次构建里还没有这个改动。
- **沙箱真的挡住了什么**：CSP 是否拦住了 `fetch`、导航是否真的被 CANCEL —
  页脚跑通只证明"该放行的放行了"，没证明"该拦的拦住了"。要验这个，需要一个
  故意联网、故意跳转的插件。
- **Android / iOS / macOS**：只在 Windows 上跑过。
