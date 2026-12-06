# 插件同步接线：走哪条路

## 查证结果（不是猜的）

- 同步引擎的每个 family 都绑一张**表**；`SyncFamily.table` 必填。
- 但 `extension_entity_rows` 是**通用文档表**：`kind + id + payload`。业务族就搭在它上面——
  `compressionTemplate`、`compressionRecipe`、**`skill`**（技能，`blobColumns: ['payload']`）。
- 所以插件同步**不需要改 schema**，只需要一个新的 `kind`。
- 「仅本机」也已有现成机制：`syncBusinessKey(<kind wireName>, id)` 写进
  `readLocalOnlyKeys` 那个集合，MCP 服务器就是这么做的（`mcp_local_only_form.dart:113`）。

## 要动的地方

| 位置 | 改动 |
|---|---|
| `BusinessEntityKind` | 加一个 `plugin`（wire name `plugin`）——「仅本机」的 key 由它派生 |
| `kSyncFamilies` | 加 `SyncFamily(name: 'plugin', table: 'extension_entity_rows', kind: 'plugin', scope: business, blobColumns: ['payload'])` |
| `_kindsOfTheBlobPlane` | 加 `plugin-dir`（目录 zip 的 blob kind） |
| `SyncDataPlane` | 加 `pluginDirectories:` 参数，照技能那 6 处钩子（发布、取回、删除、清缓存） |
| `SyncProvider` | 构造 `PluginDirectorySync(<appData>/plugins)` 并传进去 |
| 详情页 | 一个「仅本机」开关，读写 `syncBusinessKey('plugin', id)` |
| 安装/卸载 | 写/删 `extension_entity_rows` 的 `plugin` 行（id、payload 索引、updated_at） |

## 你必须知道的一处代价

仓库规矩写着：**新的业务实体 kind 必须在 `kelivo_vocabulary.dart` 里声明它的 Kelivo 存档处置**，
否则 pin 测试会失败。也就是说：

- 要么把插件行标成"Kelivo 读不了"（存档里被跳过）——我认为这是对的，Kelivo 没有插件概念；
- 要么给它一个 Kelivo 侧的名字——不存在。

选前者的话，`verify.py --forward` 与存档兼容性测试会要求一条明确的 disposition 记录。

## 我不确定的（想请你定）

1. **数据同步的粒度**：整目录一个 zip（跟技能一样），还是"代码一个 blob、`data/` 一个 blob"？
   分开的好处是「仅本机」可以只作用于数据；坏处是两套 blob。
2. **安装是否自动发布**：装上一个插件就立刻写行、推 blob（我倾向是），还是等第一次同步周期？
3. **插件行要不要进备份**：同步与备份是两根轴。Kelivo 的备份读不了 `plugin` kind，
   所以进备份会破坏 Kelivo 兼容性（底线 1）——我倾向**不进备份，只走同步**。

第 3 条如果不这么处理，就会撞上你的第一条底线，所以我需要你确认。
