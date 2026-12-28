# #1168 · D-A — 合并结果用一个 +1ms 的 mtime 出头

**问题（coder 实测，不是推演）。** B2 的合并落地把 mtime 归一到 `max(本机, 对端)`，
初衷是让两边算出同一个 `SyncAgreedFile`，从此走 `mine == peers → none`。
但合并后两边内容**不同**（一方是并集，另一方还是自己那半）、mtime **相同**，
于是下一轮落进 `incomingBusinessRowWins` 的 device-id 平局（`sync_merge.dart:414-416`）。
平局的赢家出 `iWin`，`iWin` 不搬字节（`_planWorkspaceFile:738-759`）—— 只有输家去抓。
**如果平局判给「没合并的那一边」，并集就永远留在合并者身上。**

实测：A=`device-z` 在 2000 写，B=`device-a` 在 1000 写，六轮之后
`a=[{"at":2}]`、`b=[{"at":1},{"at":2}]`、两边 mtime 都是 2000，没有报错、不再移动。

## 改法

```
landMerge(local, remote):
    merged = PluginDataMerge.merge(local, remote)
    changed = merged != local                      # 合并真的加了东西
    mtime   = changed ? max(mine, peers) + 1 : max(mine, peers)
    write(merged); setMTime(mtime)
    ledger[path] = SyncAgreedFile(stamp(mtime), stamp(mtime))
```

- 合并**改变了字节** → 合并者的版本在下一轮凭 mtime 结构性胜出 → 对方必须抓过去（`peerWins`），
  抓过去再合并是幂等的（`merge(x, x) = x`）→ 两边同字节、同 mtime → 之后 `none`。
- 合并**没改变字节**（对方的内容已经在里面）→ 保持 `max`，不制造无谓的胜负。

trace 的结果：任意 device-id 顺序都在 2–3 轮内收敛，最终 mtime 两边相等。

## 代价

- mtime 对合并文件来说不再是真实写入时间（**本来就不是**：归一到 `max` 已经是一个约定）。
  `+1` 只让这个约定偏向「刚合并的一方」，语义上可以一句话写清。
- 依赖 mtime 的插件代码会看到「这个文件比两个输入都新 1ms」—— 账本类文件没有这种读者。
- 需要一条测试盯住**四种 device-id 顺序**都收敛，而不只是眼下这一种。

## 为什么不选「两边都发」（D-B）

D-B 更诚实，但要给 `WorkspaceFileAction` 加一个成员，这个枚举的每个 switch 都得处理它
（计划、账本推进、发送循环、抓取循环、上限、报告），是同步模块最贵的一处爆炸半径。
D-A 只改落地的一行判定，且不改变任何「谁赢」的公开语义。
