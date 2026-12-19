# 插件版本系统

## 问题

1. 内置样例会随主体迭代更新；用户从别人那里装的插件也可能有新版。
2. 用户可能改内置插件的文件（改个样式、加一行）。新版本装上时，**不能悄悄覆盖**。

## 记录什么

安装（无论来自内置资产、导入的 zip，还是创造套件）时写一份 **`.install.json`**：

```json
{
  "source": "builtin",
  "version": "0.1.1",
  "installedAt": "2026-11-30T10:00:00Z",
  "files": {
    "plugin.json": "sha256:...",
    "main.lua": "sha256:...",
    "ui/index.html": "sha256:..."
  }
}
```

- **设备本地**：不进同步、不进存档（和 `.sync-*` 一样被导出排除）。它描述的是"这台设备上这次安装"，不是插件内容。
- `files` 是**基线**：更新时的三方比较以它为准。

## 怎么判断"有新版"

| 来源 | 判断 |
|---|---|
| 内置 | 资产里的 `plugin.json` 版本 vs 已安装版本，semver 严格大于即"可更新" |
| 导入 zip | 导入同 id 时弹"X → Y，是否更新" |
| 创造套件 | 保存时若 id 已存在，同样走更新流程 |

用户自己改过的插件不该被当成"有新版"——只有**来源确实提供了新版本**时才算。

## 三方比较（关键）

对每个文件 `f`：

| 基线 | 磁盘（用户） | 新版 | 决定 |
|---|---|---|---|
| = | = | 变 | 用新版 |
| = | 变 | = | 保留用户的 |
| = | 变 | 变 | **冲突**：保留用户的，新版那份存到 `.update/<version>/` |
| 无 | 无 | 有 | 用新版（新增文件） |
| 有 | 无 | = | 用户删了它：**不恢复**（用户的删除是决定） |

`data/` 永远不参与更新——它是用户数据，不是插件代码。更新只碰代码文件（`plugin.json`、`main.lua`、`ui/`、`icon.svg`），以及 `.install.json` 自身。

伪代码：

```dart
Future<PluginUpdatePlan> planUpdate(pluginId, newVersionFiles) async {
  final baseline = await readInstallRecord(pluginId);   // files: {rel: digest}
  final disk = await digestFolder(pluginId);            // 跳过 data/ 与点文件
  final plan = PluginUpdatePlan();
  for (final entry in newVersionFiles.entries) {
    final base = baseline.files[entry.key];
    final mine = disk[entry.key];
    final theirs = entry.value;
    if (mine == null && base != null) { plan.userDeleted.add(entry.key); continue; }
    if (mine == base) { plan.replace.add(entry.key); continue; }   // 没动过
    if (theirs == base) { plan.keep.add(entry.key); continue; }    // 只有用户改了
    plan.conflict.add(entry.key);                                  // 两边都动过
  }
  return plan;
}
```

应用：`replace` 直接写；`keep` 不动；`conflict` 不动 + 新版的副本写进 `.update/<version>/`。最后重写 `.install.json`（版本、文件摘要）。

## UI

- 列表行：`可更新` 时一枚小标。**没改动过**直接点即更新；**有改动**时标成琥珀色的「要你选」，点开是预览对话框，说明要替换几个、保留几个、哪些冲突。
- 详情页：版本号旁边同一条信息。
- 没有新版时不出现任何东西——"一直显示版本号"是噪音。

## 不做

- 不做语义化差异展示（没人写 changelog，假装有是撒谎）。
- 不做自动更新（插件是用户的东西，装什么版本由他决定）。
