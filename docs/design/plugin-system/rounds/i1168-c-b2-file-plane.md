# #1168 · C-B2 — 文件平面接管插件文件夹，但**不**放弃 `data/` 的内容合并

**先回答那个追问：「为什么一定要放弃 data/ 的合并？」——不必。** 上一版把这条写成了 B 的前提，
是我把「文件平面只做逐文件 LWW」当成了不可动的东西。它不是：平面只有一处需要知道「这个文件怎么合并」，
而那条规则**已经写在 `plugin.json` 里**（`PluginMergeRule`，union/additive）。B 可以把它接进来，
代价从「丢能力」换成「多一次收敛回合」。

## 一、形状（相对上一版只加一节，不减）

1. `SyncFileRootKind.pluginFolder('plugin-folder')`（`sync_models.dart:423-443`），root id = 插件 id，
   根目录 `<appData>/plugins/<id>/`，遍历沿用 `_travels`（`.install.json`、`.superseded/`、`.sync-*` 不参与）。
   只有「已安装且不是 local-only」的插件才出现在表里。
2. 删除：`_planWorkspaceFile`（`sync_merge.dart:711-760`）已经在做「同意过的文件缺席 = 删除」，
   而且是**双向**的（`iDelete` / `peerDeletes`），不需要新判定。基线由 `advanceWorkspaceBaseline`（`:774`）推进，
   上限由 `capWorkspaceLedger`（`:833`）按整根丢弃 —— 两种都是现成的。
3. 行的摘要退回纯载荷摘要：`digestCoversDirectory`（`sync_data_plane.dart:892-893`）去掉 plugin，
   `pluginHashes`（`sync_models.dart:1600`）、`plugin-dir` blob、`applyZip/exportZip/zipToCache`
   一并删除。`plugin` 行从此只是一行记录。
4. **整插件卸载仍走行级删除**（#1182 的两块：行摘要不抖、checkpoint 保留到两边都不持有）。
   文件平面这边规定：**某插件的 root 不在表里 = 没有意见**（不变、不删），
   因为「删掉整个插件」的意图由行承载，不能让「root 缺席」再表达一次 ——
   否则一个刚启动、还没扫完盘的设备会把它自己那一百个文件读成「我全都删了」。

## 二、内容合并怎么接（新增的那一节）

平面的计划是纯的（`planWorkspaceContent` 只有 stamp，不碰字节），所以合并放在**落地**这一侧：

```
# 载入一个 mergeable 路径时（规则来自 plugin.json 的 PluginMergeRule）
land(path, bytes, peerStamp):
    if exists(local) and sha256(local) != sha256(bytes):
        write(local, PluginDataMerge.merge(local, bytes, rule))
        setMTime(local, max(localStamp.mtimeMs, peerStamp.mtimeMs))   # ← 关键
    else:
        write(local, bytes)
```

`max(mtime)` 是这里唯一的新机制，作用是让「合并结果」在两个设备上**具有相同的 stamp**：
`_planWorkspaceFile:738` 的 `mine == peers → none` 先于账本判定，于是两边一旦都合并过，
就自动进入「一致」，不需要第三个版本号，也不需要 hash 进账本。

账本记 `SyncAgreedFile(merged, merged)`（合并后的 stamp 对，两边算出来相同）。

这会多一个回合，但会收敛：
- A（mtime 100）与 B（mtime 200）都改了同一份账本 → 冲突 → `peerWorkspaceFileWins` 定 B 赢；
- A 抓取 B 的版本并合并 → A 得 `A∪B`，mtime 归一为 200；
- 下一回合 B 发现 `(A∪B, 200)` 与自己的 `(B, 200)` 尺寸不同 → 冲突 → 这次 A 赢（同 mtime 比 deviceId）
  → B 抓取并合并（幂等，`merge(x, x) = x`）→ B 也是 `(A∪B, 200)`；
- 再下一回合 `mine == peers` → `none`，此后不再动。

对比今天的 zip 侧：`applyZip` 在一次落地里就合并（`plugin_directory_sync.dart:141-162`），
少一次往返，但代价是它永远不知道「合并结果两边是否一致」，于是行摘要永远比不上
（`combineSkillDigest` 三个调用点必须逐字节相等），这才是「删了又复活」的另一半。

## 三、代价（和上一版的差别）

| 上一版 B 的代价 | B2 变成 |
| --- | --- |
| 放弃 `data/` 的 union 合并 | **不放弃**：`PluginMergeRule` 作为「可合并路径」谓词接进落地 |
| —— | 冲突合并多一个收敛回合（一次往返，自愈，不产生错误状态） |
| 协议 +1；`pluginHashes`/zip 全删 | 不变（这是 B 的本钱：一套账本一条删除规则） |
| 一二百个小文件改逐文件路由 | 不变：需要实测插件文件夹的典型文件数，账本上限整根丢弃 |
| 触碰最老的同步代码 | 不变：`planWorkspaceContent` 与账本逻辑不改，只加一个 root kind 和落地钩子 |

## 四、落地顺序（这次是真删东西，按可回退顺序）

1. `SyncFileRootKind.pluginFolder` + 插件根的遍历与表（tests：安装/卸载/`data/` 一层的表内容）。
2. 行摘要去文件夹 + 删 `pluginHashes`/`plugin-dir` blob；协议 16。
3. 落地钩子：`PluginMergeRule` → mergeable 谓词 → 合并 + mtime 归一 + 账本记 `(merged, merged)`。
4. 删 `PluginDirectorySync` 的 zip 全部与 `applyPluginBlob` 三兄弟；`sweep()` 保留（清理 `.sync-new-*`）。
5. 回归：单测覆盖「删一个 `data/` 文件 → 对端删除」「两边各写一条账本 → 一回合后两边都是并集」
   「冲突后第三回合进入 none，不再传输」；再加真机复测。

## 五、我不再坚持 A 的理由

A 只改删除判定，代价最小，但它把「插件文件夹」这件事**留在第二套载具里**：
一套账本是 stamp 对（文件平面），一套是 hash 集（zip），两套都要维护一致性，
下一批需求（重命名、目录级删除、冲突可见）还得写两遍。B2 之后项目里只有一个答案：
**文件是 stamp 对 + 删除由缺席表达**；插件只是又一个 root kind。
