# 清单声明主机，CSP 原样照填

## 你的意思，落到 CSP 上是什么

清单里写：

```json
"http": { "connect": ["https://api.deepseek.com", "bigmodel.cn", "*.bigmodel.cn"] }
```

宿主合成文档时，把它原样拼进 CSP：

```
Content-Security-Policy: default-src 'none';
  script-src 'sha256-…'; style-src 'unsafe-inline';
  connect-src https://api.deepseek.com bigmodel.cn *.bigmodel.cn
```

页面就只连得到这三个来源。**没有 `http` 能力时填 `'none'`**——于是"授权卡说这个插件会联网"
第一次变成真的：能力决定 CSP，CSP 决定出口。

## 三个必须知道的坑

1. **裸主机名在我们的文档里永远匹配不上。**
   `bigmodel.cn` 不带 scheme 时，CSP 会拿"文档自己的 scheme"去配——我们的文档是
   `loadData` 出来的，scheme 不是 http(s)。所以 `bigmodel.cn` 这一条形同虚设。
   → 宿主**必须补全**：声明里没有 scheme 就补 `https://`。
2. **`*.bigmodel.cn` 不匹配 `bigmodel.cn` 本身。** 要两个都写
   （`bigmodel.cn *.bigmodel.cn`），或者宿主在补全时自动加上裸域。
3. **路径只支持末尾的 `*`**，中间不能通配：`https://api.example.com/v1/*` 可以，
   `https://api.example.com/*/v1` 不合法（整条会被浏览器忽略，等于什么都没放开）。

还有一条：`https:` 这种 scheme 通配是合法的，`*` 也是合法的。它们的意思是
"任何 https 地址"和"任何网络地址"——也就是没有约束。

## 要你拍的

**插件能不能在清单里写"全网"**：

### C1｜只能写具名主机（含 `*.` 子域通配）

`https:`、`*` 一律在清单校验阶段拒绝（和现在拒绝错误 `runtime` 是同一种机制，一条错误信息）。

- 授权卡永远说得清："这个插件会连 api.deepseek.com 与 *.bigmodel.cn"。
- 代价：想访问任意地址的插件（比如一个自选搜索源的工具）得把主机一个个列出来。
  我认为这正好——列不出来，说明作者自己也不知道它连哪。

### C2｜全网声明也放行

`"connect": ["*"]` 或 `["https:"]` 原样照填，页面能连任何地址。

- 插件写起来最自由。
- 代价：卡片只能写"可以访问任意网络地址"，能力声明又退回成提示。

## `http` 能力与它会不会重复

不会，因为这正是它的位置：**能力决定 CSP**。一个插件不声明 `http`，
页面拿到的就是 `connect-src 'none'`，它写 `fetch()` 也只是个被拦掉的调用。
声明了，才按它列的主机开口。宿主侧那个 `http` 转发操作（现在还是 `_todo`）
将来存在与否都不影响这条边界——页面自己的出口已经按声明限死了。

## 我的建议

**C1。** 理由只有一句：C2 让授权卡重新变成假话，
而我们刚刚才把它做成真的。
