# 队列插话：先看 1:1 怎么做

调研对象：当前工作区的队列与 handoff 实现。结论放在最后。

## 1:1 的行为

一条上一条回复还没结束时发出的消息，走的是同一条 FIFO：

1. `HomeViewModel.sendMessage` 发现会话忙（流式回复 / 发送占位），把整条输入放进
   `_queue[conversationId]`，不插进正在生成的回复里
   （`home_view_model.dart`，`enqueueQueuedTurn`）。
2. 正在跑的 turn 结束时，`ChatActions._setConversationLoading(false)` 触发
   `onLoadingChanged` → `HomeViewModel._onLoadingChanged` →
   `_drainQueuedInputIfReady`（`home_view_model.dart`）。
3. `_drainQueuedInputIfReady` 一次只取队首一条（`queue.first`），发给
   `_sendMessageToConversation`，然后返回。**下一条不会跟着发**。
4. 有工具调用时，`takeHandoff` 让正在跑的 turn 在下一个 step 边界收尾，队首消息
   立刻开始自己的 turn（`_hasHandoffReady` / `_startHandoffSegment`）。仍然是一
   条消息一个 turn。

由此得到 1:1 的节奏：**一条排队消息 = 一个完整的助手 turn**。两条消息同时排队时，
第一条先得到自己的回复，第二条要等第一条的 turn 结束才会发出；它们不会背靠背出现，
也不会被批量插入。

## 群聊现在的行为

群聊的「turn」是一整轮：轮次期间 `isGroupRoundLoading` 一直为 true，用户消息只能
排队；只有 `onGroupRoundFinished` 会触发 `_drainQueuedInputIfReady`，同样是**一次
一条**。

所以群聊的队列形状和 1:1 完全一样，只是把「turn」换成了「round」：

- 一轮结束 → 发一条排队消息 → 这条消息开新一轮；
- 如果还有第二条，它要等新一轮结束。

## 需求新增的只有一件事

「助手回复完就插话」并不需要新的队列：

- 在当前回复结束后结束本轮（而不是等本轮自然结束）；
- 如果导演决策正在路上，就作废它（中止请求、丢弃答案）；
- 之后仍然走已有的 `onGroupRoundFinished` → 排空一条。

## 三种可选形状与改动量

| 形状 | 行为 | 改动 |
| --- | --- | --- |
| **A. 一轮发一条** | 第一条消息在当前回复后插入；第二条等新一轮结束 | 最小：只需「回复边界结束本轮 + 作废导演决定」 |
| **B. 每条回复让一条** | 每条排队消息都在下一条回复后插入 | A + 一个「队首是否是用户消息」的谓词，在每条回复后查一次 |
| **C. 成批插入** | 队列排空前新一轮不开口，多条消息背靠背落地 | A + 谓词 + 排除「本轮自己那条消息」的标记；可能产生零回复轮 |

## 结论

1:1 的节奏是「一条消息一个 turn」，群聊里最小的等价物是 **A（一轮发一条）**：
它不改动现有排空逻辑，只加「在回复边界提前结束本轮」。

但 A 有一个与 1:1 不同的地方：1:1 里排队消息最多等一条回复，A 里第二条消息可能等
一整轮（最多 `maxSpeakerTurns` 条回复）。

**B** 用一条额外规则把这个差异补上：每条排队消息都只等一条回复。它比 A 多一个谓词
和一处检查，但仍然复用同一个排空入口，不新增第二种队列。

C 改动最大，也最不像 1:1（1:1 从不把两条用户消息背靠背发出去），不建议。

推荐 **B**：它是「改动小」和「和 1:1 的节奏一致」重合的那一点；A 只省掉一个谓词，
却让第二条消息退回「等一整轮」——那正是这次要改掉的体验。
