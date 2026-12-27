# #1168 · C-A — 一个插件文件夹的「同意集」

**结论先行。** 插件文件夹今天只有一个**哈希**作为记忆（`SyncCheckpoint.pluginHashes`，
`sync_models.dart:1600`），哈希只能回答「一样还是不一样」，回答不了**哪一个文件没了**。
所以 `applyZip` 只能写、不能删（`plugin_directory_sync.dart:86-169`，`:163` 把文件夹收敛成两边的并集），
而卸载掉的插件在对端下一次 `catalog.scan()` 里原地复活 —— 2026-12-21 真机复现。

**提议**：给**每个（对端, 插件）**记一份同意集 —— `relpath → sha256`。删除不再是新语义，
就是「上次双方都有的文件，这次对方的包里没有，且本机自上次以来没改过」。

## 一、为什么是「集」而不是「哈希」

- 今天的 `hashOf`（`plugin_directory_sync.dart:339-359`）已经把文件夹算成一串
  `path\0hash` 排序后的哈希 —— 信息其实一直在，只是**算完就丢了**。
- 每个包的 `zip` 里带着发送方的**全部文件**，所以「包里没有」本身就是一条事实，
  `applyZip` 现在把它丢掉了（只遍历 staging 里存在的文件）。
- 三个调用点必须对齐的老问题（`sync_data_plane.dart:875-893` 的注释）说的是同一件事：
  摘要由行载荷 + 文件夹哈希拼成（`combineSkillDigest`，`:1066-1072`），
  任何一处漏掉文件夹就永远比不上。同意集不改变这条，只是让「文件夹这一侧」有内容可读。

## 二、形状

```dart
// sync_models.dart — 每个对端一份，跟 workspaceFiles/sessionFiles 的账本同一个位置
class SyncCheckpoint {
  ...
  /// pluginId -> (relpath -> sha256)。**双方上次都持有、且逐字节相同**的文件。
  final Map<String, Map<String, String>> pluginFolders;   // 'pf' 上线路由用
}
```

- **上限**：每插件 4096 条、整表 512 KB。超限的插件**退回今天的行为**（只有文件夹哈希，不删文件），
  并在日志里点名 —— 一个会无限增长的账本就是一个泄漏。
- **`dirHash` 不变**：仍是对同一份集算 `sha256(sorted "path\0hash")`，
  所以 `SyncBlobEntry.contentHash`、hello 的 `pluginHashes`、行摘要全都不用动。
  一个函数出两个视图（哈希 / 集），是这次改动的关键点。
- **`.install.json`、`.superseded/`、`.sync-*` 不进集**（`_travels`，`:238-241` 已经是这条规则）。

## 三、谁记账

**只有「应用了包」的一侧记账**，发送方不记。理由：删除只能由收到包的一方执行，
而它需要的基线正好是「上一次我应用这个对端的包之后，我们俩都有的那些文件」。

```
onApplyZip(peer, id, zip):
  peerSet = { rel: sha256(bytes) for each file in zip }      // 发送方的全集
  agreed  = checkpoint(peer).pluginFolders[id] ?? {}          // 上次的同意集

  # 1. 删除：上次都有的，这次对方没有，本机也没动过
  for rel, hash in agreed where rel ∉ peerSet:
      if rules.union(rel): continue              # 可合并内容永不因缺席被删（ledger 之类）
      if !exists(id/rel): continue               # 本机早就没了
      if sha256(read(id/rel)) != hash: continue  # 本机改过 → 改胜过删，保留并会在下轮发出
      recycle.stagePluginFile(id, rel)           # 与本地卸载同一去处，可撤销
      delete(id/rel)

  # 2. 写入（逐文件 LWW，与今天相同：包里的 mtime 对本地 mtime）
  for rel, entry in zip:
      if rules.union(rel) && exists(id/rel):
          write(id/rel, merge(local, remote));  continue
      if exists(id/rel) && !peerFileWins(entry.mtime, entry.hash, localStat, localHash):
          supersede(local); continue             # 本地更新 → 保留，记进抄本
      write(id/rel, entry.bytes)

  # 3. 记账：只记「逐字节相同」的路径 —— 没收敛的文件不进集，因此永远不可能触发删除
  checkpoint(peer).pluginFolders[id] =
      { rel: hash for rel, hash in peerSet where exists(id/rel) && sha256(read) == hash }

  return ApplyOutcome(applied: true, converged: agreedAfter == dirHash)
```

三条性质，正是今天缺的：

1. **没收敛就不进集**：并集合并、本地更新、合并后的账本 —— 这些路径不进同意集，
   所以它们永远不会被读成「对方删了它」。下一轮照常再发一次，自愈。
2. **删除只发生在「上次同意、这次缺席、本机未改」**：三条同时成立才算删除，
   不需要墓碑、不需要新 wire 字段，也不需要用户回答「哪边赢」。
3. **幂等**：同一个包应用两次，第二次的删除集合为空（文件已经不在了），写入也无变化。

## 四、`applyPluginBlob` 的返回值得改

```dart
// sync_data_plane.dart:1213-1229 现在：
await dirs.applyZip(...);
return await dirs.hashOf(id) == dirHash;      // 「文件夹必须等于对方的哈希」
```

并集合并、本地更新、账本合并这三种情况**合法地**让文件夹不等同对方的哈希。
今天这个 `false` 会让 blob 留在 `pendingBlobs` 里反复重试（`:1204-1212` 的注释已经写出了这个病），
而重试的每一次都重跑一边合并。改成：

```dart
final outcome = await dirs.applyZip(id, bytes, agreed: ..., rules: manifest.mergeRules);
return outcome.applied;     // 「这个包处理完了」；是否逐字节相同由 outcome.converged 表达
```

`converged` 只用于日志与「还差哪些路径」的后续补发，不用于重试判定。

## 五、与 #1182 的三块的关系

| #1182 已有的 | 在这里的角色 |
| --- | --- |
| `_publishRow` 不再无条件改 `updated_at` | **不变**：行摘要不抖，`planRowSync` 才可能读到「一致」 |
| checkpoint 保留到期两边都不再持有该行 | **不变**：整插件卸载靠这条（行级删除） |
| 落地后重载页面 | **不变** |
| 缺的部分 | **同意集 + 删除 + 合并规则接线**（`applyPluginBlob` 传 `manifest.mergeRules`，今天传的是 `const []`，`:1227`） |

关键分工：**整插件卸载走行级删除**（行没了 → `deleteBusinessRow` 的 plugin 分支删代码、留 `data/`）；
**文件夹内部的删除走同意集**（行没变，例如 `cpl-personal-track` 的 `saveFocus()` 删 `track/focus.json`）。
两条路互不依赖，且都不需要「absence 可读」那套摘要推理。

## 六、失败模式与代价

| 情形 | 行为 |
| --- | --- |
| 传到一半断开 | 包不完整 → 删除集合里可能有对方其实还持有的文件？**不会**：删除只看 `agreed`，而 `agreed` 是上次成功应用后写的；半途失败不写 checkpoint，下一轮重来 |
| 本机改了文件、对方删了它 | 保留本机版本（改胜删），下一轮发出；对端记成「本地更新」并保留 → 两边最终收敛到改后的内容 |
| 三台设备 | 基线是**每对端**的（checkpoint 本来就是每对端一份），A 与 B 的删除不会污染 A 与 C 的基线 |
| 对方从未应用过我的包 | 它没有基线 → 不删任何东西（安全侧） |
| 插件标记为 local-only | 根本不上线（`plugin_folder_policy`），同意集也没有条目 |
| 文件夹超过 4096 个文件 | 退回哈希语义（不删），日志点名 |

代价：`SyncCheckpoint` 多一张表（持久化，读不到/格式坏 → 空表 = 不删，安全侧）；
`applyZip` 多一次基线读与一次 re-hash（每次落地一次，和今天的 `hashOf` 同量级）；
协议号要 +1 吗？**不需要** —— 同意集只存在本地 checkpoint 里，不上线。
但 `SyncCheckpoint.fromJson` 要宽容解析，旧文件读到「无此表」就是空表。

## 七、落地顺序（一个 PR，即 #1182 扩大后的范围）

1. `SyncCheckpoint.pluginFolders` + 宽容读写 + 上限（tests：旧 JSON、坏表、超限）。
2. `PluginDirectorySync` 的 `hashOf` 与 `agreedSetOf` 共用一个遍历（一个函数出两个视图）。
3. `applyZip` 收 `agreed` + 删除分支；`applyPluginBlob` 写回新集合并返回 `applied`。
4. `applyPluginBlob` 传 `manifest.mergeRules`（今天漏掉的接线，独立一行）。
5. 回归测试：真机那一条路径写成单测 —— 安装 → 同步 → 删一个 `data/` 文件 → 再同步 → 对方仍是删掉的；
   再补一条「对方在本机删后重新发布 ×2」的抖动测试。
6. 真机复测（同一台手机 + 对端），通过才算完。
