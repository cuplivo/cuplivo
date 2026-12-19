# 会话输出文件面：把 workspace 文件面抽成通用 FileRoot

## 决策

新增第二种文件根 `session-outputs`：与现有 `workspace` 文件根共用同一套
walk / plan / land / recycle / 进度 / 推送回退，而不是复制一份 workspace 文件面。
同步协议从 13 升到 14，按 `fileSessionId` 归并，默认同步，不新增开关。

## 为什么是通用根

第二个文件面要复用的不是“一段代码”，而是这些规则：

- 路径安全：`workspacePathWithin`、`isSafePathSegment`、符号链接逃逸拒绝
- 版本戳：`WorkspaceFileStamp(size, mtimeMs)` 与双向 `SyncAgreedFile`
- 决策表：相等 / 已同意 / LWW / 删除 / 回收站
- 上限：每根 2,000 文件、总计 20,000 条 ledger，超限整根不广播
- 传输：逐文件流式、临时文件 + 重算 plan + rename、失败下轮重试
- 报告：每个 peer 的 sent / fetched / missing / replaced 计数

复制一份的实现会让同一规则出现两个版本；下一次改上限或冲突规则时，
第二个实现就是 bug（见 AGENTS.md 的 blast radius 一节）。抽取之后，
workspace 的现有测试就是这次重构的回归契约，session-outputs 只增加
“根”和“表”两层。

## 数据模型

### 线上的根与表

```json
"sessionFiles": {
  "<fileSessionId>": {
    "outputs/report.md": [12345, 1766000000000],
    "outputs/chart.png": [9001, 1766000000123]
  }
}
```

- 根键是 `fileSessionId`，不是会话 id：普通会话等于会话 id；共享父文件的
  子代理等于父会话 id（`Conversation.fileSessionId`），这样两个会话不会
  对同一个 `outputs/` 目录各广播一份。
- 根键是单段路径：先 `isSafePathSegment`，再经本地会话解析出
  `fileSessionId`；对端给的键不能直接拼路径。
- 表键是 POSIX 相对路径，值是 `[size, mtimeMs]`，沿用
  `WorkspaceFileStamp`。
- 根“缺席”= 本设备不共享这个根（无意见）；根“存在但空表”= 本设备共享
  这个根且没有文件。删除规则依赖这个区别，和 workspace 完全一致。

### checkpoint

`SyncCheckpoint` 增加与 `workspaceFiles` 并列的 `sessionFiles`：

```text
sessionFiles: { fileSessionId: { relPath: SyncAgreedFile(mine, peer) } }
```

旧 checkpoint 没有这个字段就是空 ledger：所有本地输出按 `iSend` 重新
提议，保守但正确；不需要迁移，也不需要兼容层。

### 广播规则

一个根出现在本轮表里，当且仅当：

1. 本地 `outputs/` 非空，或
2. ledger 里仍有这个根的已同意条目（这样“对端删光”能被看到）

两个条件都不满足就缺席，读作“无意见”，不会触发删除。

## 数据流

1. **walk**：枚举本地 `sessions/<fileSessionId>/outputs/`，只走真实存在的
   目录；每个根独立限 2,000 文件，超限整根不广播并计数。
2. **advertise**：`sessionFiles` 与 `workspaceFiles` 一起放进 hello /
   push 第一页；只在表非空或 ledger 非空时出现。
3. **plan**：对每个根调用同一个 `planFileContent`（现
   `planWorkspaceContent`），输入 `{local, peer, agreed}`，输出
   `none / iSend / peerSends / iWin / peerWins / iDelete / peerDeletes`。
4. **fetch**：responder 对 `peerSends` 逐文件请求
   `POST /sync/file`（`kind=session-outputs`, `root`, `path`）；失败文件
   进入 push 回退的请求列表，由 initiator 用同一个连接推送。
5. **land**：临时文件 → 重算该文件的 plan → 校验 stamp → rename →
   设置 mtime；输家进回收站，不静默覆盖。
6. **delete**：peer 空表 + ledger 已同意 → 删除；根缺席 → 不删。
7. **report**：`sessionFiles`, `sessionFilesMissing`,
   `sessionFilesPushed` 计数进入现有 per-peer report 与 breakdown。

## 不变式

- **协议 14**：hello 严格相等，两端一起升级；不写 13 的兼容分支。
- **确定性**：同 workspace 的 LWW（`COALESCE` 语义由 size+mtime 承担，
  平手按 deviceId），两端独立算出同一结果。
- **幂等**：同一 stamp 重复 land 不改变内容；ledger 只在双方确认后前进。
- **路径安全**：wire 根键单段校验 + 本地会话解析；relPath 必须落在
  `<data>/sessions/<fileSessionId>/outputs/` 内，拒绝 `..`、绝对路径、
  NUL、Windows 设备名和符号链接逃逸。
- **不新增开关**：输出随会话走；删除会话即删除其输出；不提供“只同步
  部分 outputs”的规则。
- **不移动文件**：落地保持本地现有拼写；大小写变体交由 #1161 的
  canonical key 处理，输出面不另写一套。

## 失败模式

| 场景 | 行为 |
|---|---|
| 对端离线 / 传输中断 | 未确认文件留在 ledger 外，下一轮重试；不删除 |
| 对端还没有会话行 | 先落文件；行在同一轮到达；链接在下一帧可用 |
| 根键在本地无对应会话 | 不落盘，记 missing，下一轮再试；不创建任意目录 |
| 双方同时改同一文件 | LWW；输家进回收站；报告计数 |
| 根超 2,000 文件 | 整根不广播，报告“未同步的根”计数，peer 读作无意见 |
| 磁盘满 / rename 失败 | 该文件 missing，其余继续；不进 ledger |
| 对端删除整个会话 | 会话行删除 → 本地清理；ledger 条目随会话删除一起清理 |
| 只同步了一半的输出 | 缺席文件不进 ledger；下一轮继续，不会被当成删除 |

## 协议与迁移

- `kSyncProtocolVersion` 13 → 14；`SyncDeltaBatch` 增加
  `sessionFiles`（hello 只带清单，不重复整张表）；`/sync/wsfile` 泛化为 `/sync/file`，用 `kind` 区分
  `workspace` 与 `session-outputs`。
- 旧 checkpoint 读作空 ledger；首次同步把本地已有 outputs 当新内容推送。
- 备份不变：`sessions/` 本来就在备份资产根里；同步与备份是两条轴。
- 发布说明写“两端升级”，不写“新端兼容旧端”。

## 测试

- 两设备 loopback：会话行到达 + `outputs/x.txt` 落地 + 链接可解析 +
  Outputs 页非空。
- 子代理 `shareParentFiles`：父/子会话只出现一个根，不重复传输。
- 删除：peer 空表 + 已同意 → 本地删除；根缺席 → 不删。
- 冲突：双方改同一文件 → LWW，输家进回收站。
- 安全：根键 `../x`、relPath `../../x`、符号链接逃逸全部拒绝且不落盘。
- 上限：2,001 文件的根不广播，peer 不删本地。
- 协议：13 端 hello 被拒；14 端表往返。
- 回归：现有 workspace 文件面测试全绿（抽取的契约）。

## 实现顺序

1. `sync-file-root`：抽 `FileRoot` / `planFileContent` / `landFile`，
   workspace 行为不变，现有测试全绿。
2. `sync-session-outputs`：在 1 之上加 session-outputs 根、wire 表、
   路由、checkpoint、报告、协议 14。
3. 先于或同时于 #1161 的 canonical key 落地；两者都改 `sync_merge` /
   `workspace_content_sync`，放同一文件面分支、先 case 后 outputs，
   避免在同一文件上开两个 worktree。
4. 与 #1161、perf 的合并不交叉：本分支只动文件面与协议，不动
   session/cancel 状态机。

## 不做

- 不把 outputs 塞进 workspace（只覆盖绑定工作区，仍会断链）。
- 不做“只同步某些扩展名/某些工具产物”的规则；先让整个 `outputs/`
  按现有上限同步。
- 不在这一批做 per-file 字节上限或压缩；沿用 workspace 的逐文件流式。
