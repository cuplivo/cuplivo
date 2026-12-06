# 方案 B｜九个样例同一版本发完

> 与方案 A 唯一的差别是发布节奏：A 先发 4 个、其余按 P3/P4 逐批；
> B 全部做完再发一个 release（提交仍可分多批）。

## 会交付什么

issue 点名的 9 个 `cpl-` 样例一次到齐：

| 通路的证明 | 由哪个样例 |
| --- | --- |
| 页脚 + 用量读取 | `cpl-token-ratio` |
| 消息动作 + 阅读排版 | `cpl-reading-mode` |
| 划词 + 面板 + 表单 + 表格 | `cpl-new-words` |
| 主题注入 | `cpl-abyss` |
| 隔离 WebView + 通知 + 跨页面状态 | `cpl-personal-track` |
| WebView ↔ Lua ↔ 工具三方回调 | `cpl-chinese-checkers` |
| 工具 + 提示词注入 | `cpl-pyrun` |
| 写消息 + 网络长连接 | `cpl-qqbot` |
| 宿主本机能力边界 | `cpl-mini-phone` |

首发即覆盖 **11 个槽位里的全部**、**16 个能力里的全部**。

## 代价

- **分支要活很久。** 四个高难度样例各带独立未知量：qqbot 的官方协议与断线重连、
  pyrun 的宿主↔Python 转发、personal-track 的 1700 行 HTML 拆分、checkers 的三方回调。
  任何一个拖住，整个 release 都发不出去。
- **rebase 成本放大。** 这条分支的策略是"跟上游 rebase"，新文件越多，每次重放越重。
- **前三个样例早就可用了**（token-ratio 与 new-words 已在本机探针里端到端跑通），
  却被压着不发，用户拿不到任何反馈。
- 首次发布的风险面最大：同时开 WebView、主题注入、写消息三条通路。

## 适合

想让 issue 一次性闭环、且能接受"要么全有要么全无"的发布节奏。

## 不做

- 不分批发布（提交可以分，release 只有一个）。
- 不为单个样例做独立的热修通道。
