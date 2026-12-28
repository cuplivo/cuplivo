# #1168 · C-B — 把插件文件夹接到已有的文件平面

**结论先行。** 项目里已经有**一套**逐文件同意、逐文件删除的平面：
工作区文件与会话输出文件走 `SyncFileRootKind`（`sync_models.dart:423-443`），
计划由 `planWorkspaceContent`（`sync_merge.dart:601`）算，基线由 `advanceWorkspaceBaseline`（`:774`）推进，
账本是 `SyncAgreedFile(mine, peer)`（`sync_models.dart:394`），上限由 `capWorkspaceLedger`（`:833`）管。
它已经会做「同意过的文件缺席 = 删除」，而且是双向的。

**提议**：不新造第二套记账 —— 把插件文件夹加成第三个 root kind，
让插件代码和 `data/` 走这条已有的路；然后把 zip 那条支线删掉。

## 一、要加的

```dart
enum SyncFileRootKind {
  workspace('workspace'),
  sessionOutputs('session-outputs'),
  pluginFolder('plugin-folder');   // 新增
}
```

- root id = 插件 id；根目录 = `<appData>/plugins/<id>/`；遍历规则沿用 `_travels`
  （`.install.json`、`.superseded/`、`.sync-*` 不参与）。
- 计划、基线推进、上限、ack、抓取与重传全是现成的，插件不需要一份自己的实现。
- 删除天然成立：root 里某文件不在对端的表里 → `planWorkspaceContent` 出删除项；
  两边都在动 → `peerWorkspaceFileWins`（`:560`）按 size+mtime 定，不再有「并集」。

## 二、要删的

| 删掉 | 现在在哪 |
| --- | --- |
| `PluginDirectorySync.exportZip/_extract/zipToCache/sweep` | `plugin_directory_sync.dart:44-79, 264-325, 368-383, 385-400` |
| `applyZip` 与它的逐文件 LWW/并集 | `:86-169` |
| `SyncBlobEntry.kindPluginDir` 与 `pluginHashes` | `sync_models.dart:146, 1600`；`sync_data_plane.dart:1302-1317` |
| `applyPluginBlob/pluginBlobForHash/pluginBlobForContentHash` | `sync_data_plane.dart:1213-1253` |
| 行摘要里的文件夹哈希（`digestCoversDirectory` 的 plugin 半边） | `sync_data_plane.dart:892-893` |

行的摘要因此退回纯载荷摘要，`plugin` 行变成**只是一行记录**（名字、版本、能力），
文件夹由文件平面管 —— 这才是「行是投影」的字面实现。

## 三、代价（也是我不推荐它的原因）

1. **协议号 +1，且是唯一能接受的时刻**：`pluginHashes`、`plugin-dir` blob、zip 全下，文件路由上多一个 kind。
   两个端点必须同版本（hello 本来就拒绝对端）。
2. **`data/` 的 union 合并无处安放**。文件平面是纯逐文件 LWW（`peerWorkspaceFileWins`，`:560`），
   没有内容合并钩子。而 `cpl-token-ratio` 声明的 `data/ledger/**` 并集、以及用户明确要的
   「两台设备写同一天的账本两边都留」是**内容**合并，不是选择哪一边。
   要么给文件平面加一个 merge hook（那就是新语义，且要为每一种 root kind 想清楚），
   要么丢掉这条已声明的能力。
3. **文件数放大**：一个插件是一两百个小文件，文件平面按文件走路由、按文件记账本、按文件 ack。
   现在一个插件是一个 blob、一次抓取。工作区的文件是用户内容（少而大），插件是代码（多而小），
   两者的形状并不相同。
4. **风险面**：R-1 到 R-4 是这块最老、最是多设备边界条件的一段代码；插件摸它是把已经踩过的坑再踩一遍，
   而 C-A 只碰删除这一个判定。

## 四、什么时候它才成为对的答案

- 如果我们已经决定**放弃 `data/` 的内容合并**（声明了 union 的插件改成「谁新谁赢」），并且
- 如果我们打算把「一个文件夹作为同步单位」这条载体整体退役（zip、目录 blob 一起走），

那时 B 是干净的终局：一套平面、一个账本、一条删除规则。
**今天不是**：B 要删掉一条用户正在用的合并能力，而 C-A 不需要。
