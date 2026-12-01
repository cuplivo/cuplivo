# 性能：同一张表，Lua 与 JS 并列

测法相同：`integration_test/plugin_web_render_test.dart`（JS）/ 已封存的 Lua 基准，
同一台机器、同样的 **debug 构建**（两边的数字都带着调试与 JIT 的代价，所以是横向可比、
纵向不可引用的）。

| 指标 | Lua + WASM | WebView + JS | 倍数 |
|---|---|---|---|
| 首次渲染（含引擎启动） | 24–29 s | **592 / 712 / 742 ms** | ≈ 35–45× 快 |
| 稳态渲染（单次往返） | 1.99 s | **中位 2–5 ms**（区间 1–13 ms，n=10） | ≈ 400–1000× 快 |
| 单次脚本迭代 | ≈ 6 ms | 不适用（没有逐条解释） | — |
| Android 模拟器（API 36） | 未测 | 首次 2756 ms / 稳态中位 31 ms | — |

三次独立运行的原始行：

```
plugin-web | first 712 ms | steady median 2 ms (1–4, n=10)
plugin-web | first 742 ms | steady median 3 ms (2–6, n=10)
plugin-web | first 592 ms | steady median 5 ms (2–13, n=10)
```

## 这些数字能说明什么

- 首次渲染从**几十秒**降到**几百毫秒**，这是这次转向的直接理由：Lua 解释器比原生 Lua
  慢约 10⁴ 倍，而 WebView 用的是原生 JS 引擎。
- 稳态从**两秒**降到**几毫秒**：一次 `render` 就是一次 `callHandler` 往返 + 一次 JSON，
  没有解释开销。
- 区间（1–13 ms）说明抖动主要来自调度，不是插件代码——基准插件本身只做一次 `clock` 调用。

## 这些数字不能说明什么

- **不能引用成"产品性能"**：这是 debug 构建，release 会更快，但没有测过。
- **不含冷启动**：测量时页面已经在跑；"插件第一次被用到"的代价是首次渲染那一档。
- **只测了 Windows**：Android 的 WebView 是另一个引擎，数字不能平移。
- **只有一个插件**：池子上限 3/6 的并发代价没有测。
