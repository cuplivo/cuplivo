# 会话输出文件面：复制一份独立的 SessionOutputContentSync

## 决策

不动现有 workspace 文件面。新增一个 `SessionOutputContentSync`，复制
walk / land / recycle 的必要逻辑，单独处理 `sessions/<fileSessionId>/outputs/`。
协议同样升到 14，wire 上增加 `sessionFiles` 表，路由新增
`/sync/session-file`。

## 为什么可能选它

- 改动面小：workspace 的 1,300 行同步代码完全不动，回归风险最低。
- 可以先上线 #1160，再把两套实现收敛；适合“这一批只修 bug”的节奏。
- 输出面可以独立演进（例如以后只同步用户可见产物），不必先改
  workspace 的语义。

## 代价

- 路径安全、版本戳、LWW、回收站、上限、进度、推送回退会出现第二份
  实现；下一次改冲突规则或上限时，两处必须同时改。
- 第二份 walk/land 与 workspace 的差异会随时间扩大；这正是 AGENTS.md
  blast radius 一节要避免的形态。
- 测试要写两套相似但不同的文件面用例；CI 时间增加。
- 以后加第三个文件根（例如技能产物）时，还要再复制一次。

## 形态

- `lib/core/services/sync/session_output_content_sync.dart`：walk、
  publish、serve、applyIncoming、land、delete。
- `sync_models.dart`：`sessionFiles` 表、`SyncSessionFileRequest`。
- `sync_engine.dart`：push/fetch 里增加 session-outputs 的调用。
- `sync_server.dart` / `sync_client.dart`：`/sync/session-file` 路由。
- checkpoint：`sessionFiles` ledger。
- 报告：`sessionFiles*` 计数。

## 与通用根的差别

只共享纯函数（`WorkspaceFileStamp`、`SyncAgreedFile`、`planWorkspaceContent`）
而不抽 root；文件根解析、serve 表、land 目标、删除守卫各写一份。

## 实现顺序

1. 先落 #1161 的 canonical key（workspace 与 outputs 都需要）。
2. 再写独立的 session-outputs 文件面。
3. 协议 14 与 workspace 的 wire 改动一起发布。

## 适用条件

如果这一批的目标是“尽快修 #1160、workspace 零回归”，选它；
如果目标是“文件面以后只维护一套规则”，选通用根。
