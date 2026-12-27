# #1168 · D-B — 可合并路径的冲突：两边都发

**问题。** 同 D-A：合并后「内容不同、mtime 相同」，平局交给 device-id，
判给没合并的一方时 `iWin` 不搬字节，并集永远留在合并者身上（实测：A=`device-z`/2000、
B=`device-a`/1000，六轮后 A 只有自己那条记录）。

## 改法

问题不是 mtime 归一不够，而是**计划里没有「这条路径两边都要换一次」这个动作**。
今天的枚举只能表达「我发」或「你发」，于是一次冲突必然有一方不动。

```
enum WorkspaceFileAction { …, mergeBoth }

_planWorkspaceFile(..., mergeable):
    … 现有判定 …
    # 双方都改过（或都没有基线）且这条路径可合并：
    return mergeable ? WorkspaceFileAction.mergeBoth : <现有 LWW 结论>

引擎对 mergeBoth 的处理：
    发送循环：把我这一版发出去（与 iSend 相同的入口）
    抓取循环：把对端那一版抓下来（与 peerSends 相同的入口）
    落地：合并 + mtime 归一到 max（不 +1）
    账本：SyncAgreedFile(merged, merged)
```

两边都在同一轮里既发又收，各自合并同一个二元组 → **同一个字节串、同一个 mtime** →
下一轮 `mine == peers → none`。一轮收敛，且不需要任何「谁更新」的假象。

## 代价（这就是我不推荐它的原因）

1. `WorkspaceFileAction` 的每个 `switch` 都要新增分支：`advanceWorkspaceBaseline`
   （`sync_merge.dart:774-823`）、引擎的发送/抓取/重试、预算与报告
   （`sync_budget`、`_report`）、以及测试里穷举动作的地方。少一处就是静默不发送。
2. 「两边都发」会让一次冲突的字节流量翻倍 —— 可合并路径多半是小账本，可以接受，但要写进预算。
3. 抓取侧的授权语义：今天「请求只能命名对方在推送里已经告知的版本」
   （`SyncFileRequest` 的注释，`sync_models.dart:460-469`）。mergeBoth 让我抓一个
   对方在**推送**里给过的版本，这条仍然成立（对方发了），但要逐个确认抓取闸门仍满足。
4. 好处是诚实的：mtime 保持真实，规则可以被一句话解释清楚，「可合并」从此是一个
   计划层面的概念，而不是落地时的小动作。

## 与 D-A 的取舍

| | D-A（+1ms） | D-B（两边都发） |
| --- | --- | --- |
| 改动面 | 落地一行 + 测试 | 枚举 + 全部 switch + 预算 + 抓取闸门复核 |
| 收敛 | 2–3 轮 | 1 轮 |
| mtime 语义 | 已经是约定，再偏 1ms | 保持真实 |
| 风险 | 四种 device-id 顺序都要测 | 漏一个 switch 就静默丢文件 |
