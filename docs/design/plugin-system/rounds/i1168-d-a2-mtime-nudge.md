# #1168 · D-A2 — 合并结果用一个 +1ms 的 mtime 出头

## 先回答：为什么两边的 merge 结果会不一样？

**因为合并只发生在「收到的那一侧」，不是两边各执行一次。** 计划是对称的
（`planWorkspaceContent` 两边算出同一个结论），但**动作不对称**：
输的一侧 `peerWins` → 抓字节 → 落地时合并；赢的一侧 `iWin` → `_planWorkspaceFile:738-759`
直接结束这一轮，它的文件**根本没被读过**。所以一轮下来：

```
A（赢家，device-z，mtime 2000）: half_A         2000
B（输家，device-a，mtime 1000）: merge(A,B)     2000   ← 归一到 max
```

`merge(half_A, half_B)` 本身是确定的（`PluginDataMerge.merge` 只看两个输入），
如果两边都执行，得到的字节会完全一样。**问题不是合并函数不确定，是它只被一个人执行。**

下一轮的输入就变成了两个不同的东西：

```
A: half_A   size=N_A      mtime=2000
B: union    size=N_A+N_B  mtime=2000
```

mtime 相同、内容不同 → 冲突 → `incomingBusinessRowWins` 平局交给 device-id
（`sync_merge.dart:414-416`）。而 device-id 每轮都一样，于是**同一个判决被永久重复**：
A 永远 `iWin`（它的 peer 是 `device-a`，比自己小），B 永远 `peerWins`（它的 peer 是
`device-z`，比自己大）→ B 每轮抓一份 A 的旧版本、合并出同样的并集；A 永远看不到 B 的记录。
实测六轮：`a=[{"at":2}]`、`b=[{"at":1},{"at":2}]`，无报错、无移动。

一句话：**归一到 `max` 抹掉了唯一能打破平局的不对称（时间），把判决交给了那个永远不变的规则。**

## 改法

```
landMerge(local, remote):
    merged  = PluginDataMerge.merge(local, remote)
    changed = merged != local                     # 合并真的加了东西
    mtime   = changed ? max(mine, peers) + 1 : max(mine, peers)
    write(merged); setMTime(mtime)
    ledger[path] = SyncAgreedFile(stamp(mtime), stamp(mtime))
```

- 合并**改变了字节** → 合并者比对方新 1ms → 下一轮它结构性胜出（`iSend`），
  对方必须抓过去，抓到后合并是幂等的（`merge(x, x) = x`，`changed = false`，mtime 保持 max）
  → 两边同字节同 mtime → 之后 `none`，不再动。
- 合并**没改变字节** → 保持 `max`，不制造无谓的胜负。

两种 device-id 顺序都 trace 过，**都是两轮**：

| 顺序 | 第 1 轮 | 第 2 轮 |
| --- | --- | --- |
| 平局判给赢家（A 赢） | B 抓+合并 → union@2001；A half@2000 | A 抓 union（幂等）→ union@2001；两边一致 → `none` |
| 平局判给输家（B 赢） | A 抓+合并 → union@2001；B half@1000 | B 抓 union（幂等）→ union@2001；两边一致 → `none` |

## 代价

- mtime 对合并文件不再是真实写入时间 —— **本来就不是**：归一到 `max` 已经是一个约定，
  `+1` 只让这个约定偏向「刚合并完的一方」，一句话可以写清。
- 依赖 mtime 的插件代码会看到「这个文件比两个输入都新 1ms」。账本类文件没有这种读者；
  如果将来有，规则写在 `SyncFileRootSource.contentMergeFor` 的注释里。
- 测试要盯**四种 device-id 顺序**（A 赢/B 赢 × 谁在上游），不能只写眼下这一种 ——
  上一轮的设计就是只验证了一种顺序才漏掉它。

## 考虑过但没选

- **两边都发（D-B）**：更诚实，但 `WorkspaceFileAction` 的每个 switch 都要新增分支
  （计划、账本、发送、抓取、预算、报告），漏一处就是静默不发送。收益是把 2 轮压成 1 轮。
- **mtime 相同时「更大的文件胜」**：对并集而言恰好总是更大，但这条规则会改掉**所有**文件的平局判定，
  而它对不可合并的路径没有任何道理。
