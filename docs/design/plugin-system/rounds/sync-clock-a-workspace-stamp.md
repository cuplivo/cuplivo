# A：插件目录复用工作区那套逐文件判定（size + mtime）

## 先说清楚：粒度早就定了，我上一版问错了

| 记录 | 原文 |
|---|---|
| `rounds/decisions.md:29` | `U-Sync-2`：**逐文件 LWW + 按路径声明 union**；"账本按整条记录求并集" |
| `rounds/decisions.md:294` | "整目录换入会把对端更旧的副本盖上去。**LWW 必须逐文件判定。**" |
| `rounds/u-sync-merge.md:28` | "默认 LWW：每个文件独立，新的赢；删除用墓碑" |

所以"整包 vs 逐文件"不是待定项，"逐记录"也不是——**声明的 `union` 路径就是逐记录**，
其余逐文件。真正没定的是：**逐文件的"谁更新"用什么当钟**。

我上一版编了个 `rev` 计数器，记录里没有这东西。现在改成仓库里已有的那套。

## 仓库已有的逐文件钟

`sync_merge.dart:460-477`：

```dart
/// A file's only clock is its mtime, and an exact tie — two writes inside the
/// same millisecond — falls to the higher deviceId.
bool peerWorkspaceFileWins({mine, peers, myDeviceId, peerDeviceId})
  => incomingBusinessRowWins(
       localUpdatedAtUs: mine.mtimeMs,
       incomingUpdatedAtUs: peers.mtimeMs, ...);
```

线上的形状是 `WorkspaceFileStamp(size, mtimeMs)`（`sync_models.dart:315-321`，
序列化就是 `[size, mtimeMs]`）。ADR 0003 记录过这套的边界：FAT/exFAT 的两秒粒度、
时钟偏五分钟以上会报黄旗、同大小同 mtime 的两次写看不见。

## 这个方向怎么做

**把一个插件的目录当成一个小工作区**，不另起一套：

```jsonc
// hello / batch 里，从
"pluginHashes": { "cpl-hello": "sha256:…" }
// 变成（逐插件、逐文件，只带 size 和 mtime，不读字节）
"pluginFiles": {
  "cpl-hello": {
    "main.js":     [812, 1795200000123],
    "ui/index.html": [2048, 1795200000456],
    "data/words.json": [5120, 1795200000789]
  }
}
```

落地时逐文件走 `peerWorkspaceFileWins`：

| 情况 | 结果 |
|---|---|
| 只有一边有 | 传过去（新增 / 删除按墓碑判定） |
| 两边都有，内容哈希相同 | 只对齐 mtime，不传字节 |
| mtime 不同 | mtime 新的一方落地，另一方**留副本** |
| mtime 相同、内容不同 | 按设备 id 定（与全仓库同一条平局规则），另一方留副本 |
| 路径命中 `sync.merge` 的 `union` 规则 | **不走这条**，仍按记录合并（`plugin_data_merge.dart` 已有实现） |
| 插件目录里用户手工改过代码文件 | mtime 会变，所以正常参与判定 |

副本放 `<plugin>/.superseded/<时间戳>/<相对路径>`：插件读自己的数据时看不见它，
插件卸载时随目录删掉，同步报告里记一行"n 个文件被替换，已保留副本"。

## 代价

- **线格式要加一张逐文件表**。你说过这个无所谓（本来就升过一次），我同意：它比
  "整包哈希"只多几百字节，但换来的是逐文件判定。
- 插件数据是经 `cuplivo.store` 写的，写的时候 mtime 自然更新——**这一条是它比
  `rev` 更好的地方**：用户手工改 `main.js` 也算数，不需要额外的回落规则。
- mtime 家族的已知边界照搬：两秒粒度的卷上，同一秒内的两次写要落到平局规则（设备
  id），不是"丢"。ADR 0003 已把这些写进已知限制，这里不新增一类。

## 为什么推荐

1. **它不是一个新机制**，是仓库里已经跑了几十个集成测试的那套（工作区内容同步）。
   插件目录没有理由发明第二套。
2. **粒度与决定一致**：逐文件，声明过的路径逐记录。
3. **手工编辑也参与判定**，而这正是插件目录会遇到的真实情况（用户改 `main.js`）。
4. 上一版那条"要维护 `.versions.json`、要在 store 里加一层 rev"**整个消失**——
   mtime 由文件系统给，不需要谁维护。
