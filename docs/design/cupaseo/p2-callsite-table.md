# P2：`isRemoteAgentHost` 调用点落地表（逐处对账）

> 按 `p0-callsite-table.md` 的 47 处逻辑调用点（A 改统一 15 / B 保留独立 23 / C 分流 9）
> 逐处落地，并收口 §2 的无谓词等价检查点。行号已漂移，以符号名定位；状态以本次 diff 为准。

## 生产代码

| 文件 / 符号（原行号） | 类 | P2 落地 | 行为变化 |
|---|---|---|---|
| `assistant_provider.dart` chatAssistants（40） | A | `!isRemoteAgentHost` | host 不进聊天助手名单 |
| 同上 `_firstChatAssistant`（43） | A | `!isRemoteAgentHost` | host 不再是会话回落候选 |
| 同上 `currentAssistant` getter（48） | A | `!isRemoteAgentHost` | current 永不返回 host（退化回落除外，注释已声明） |
| 同上 `_load()` current 恢复（138） | A | `!isRemoteAgentHost` | 存盘 id 指向 host 时不恢复 |
| 同上 `setCurrentAssistant()`（359） | A | `isRemoteAgentHost` | 选中 host 不改变当前聊天助手 |
| 同上 `resolveConversationAssistant` direct/orphaned（383,385） | A | `!isRemoteAgentHost` ×2 | owner/orphaned 指向 host 时拒绝、回落 |
| 同上 `deleteAssistant()` 下限（750-751） | A 双求值 | `!isRemoteAgentHost` + 计数同改 | host 不计入下限、可随时删；注释同步改语义 |
| `harness_connection_provider.dart`（142,167,186） | B | 未动 | host 永不进 harness 探活/剪枝 |
| `home_page.dart` `_handleOpenOwner`（1149） | C | 门改 `isRemoteAgentHost`；分支内 harness→`openHarnessForAssistant`、host→`openCodingAgentForAssistant` | 先收抽屉共用；host 未配对开配对页、已配对开设置页（工作台 P3 接管） |
| `assistant_avatar.dart`（29） | B+加支 | 谓词保留 `isDeepSeekHarness`；host 落到既有首字母/自定义头像分支 | host 不画鲸标；D6 字母头像 |
| `assistant_entry_actions.dart` `openAssistantSettings`（41） | C | harness 旧路；新增 `isCodingAgentHost` → `openCodingAgentSettings`；local 不变 | host 的「编辑」进连接页，绝不进聊天编辑页 |
| 同上 copy 项（桌面 `:109-116` / 移动 `:224-227`，§2#9 缺口） | A | 两处 Copy 项加 `!assistant.isRemoteAgentHost` 门控 | **现存缺口收口**：remote 指针行不再 offered copy（UI 层；provider duplicate 仍可被其它内部路径调用，刻意不在此层拒绝以免伤合法内部复制） |
| 移动 `assistant_settings_page.dart`: hasHarness 门控（65） | B 双门控 | 保持；新增平行 `hasCodingAgentHost` 门控读 `CodingAgentHostProvider` | 无 host 的列表仍不读两 provider 中较重者 |
| 同上 `_scheduleHarnessProbes`（267） | B | 保持；新增平行的 `_scheduleCodingAgentHostProbes`（一帧至多一次） | host 懒探触发点与 harness 对称 |
| 同上 `connected`（416） | C 双数据源 | `isDeepSeekHarness&&harness.isConnected \|\| isCodingAgentHost&&host.isConnected` | 在线点同形、数据源分开 |
| 同上 onTap（423） | C | harness→`openHarnessSettings`；host→`openCodingAgentSettings` | 不变 harness/local |
| 同上 crossAxisAlignment（452） | A | `isRemoteAgentHost` | host 行同样居中（无 prompt 预览） |
| 同上 副标题（479） | C | harness→`assistantHarnessRemoteSubtitle`；host→`codingAgentHostRemoteSubtitle`（新 ARB，四语言+zh_Hant）；local→prompt 预览 | host 不再显示空 prompt 占位 |
| 同上 extentRatio（519） | A | `isRemoteAgentHost ? 0.3 : 0.6` | host 同 harness 只有 delete |
| 同上 copy 门控（523） | A | `!isRemoteAgentHost`，注释改「remote host pointer」 | host 无 copy |
| 同上 delete 预检（576） | A | `!isRemoteAgentHost && chatAssistants.length<=1` | 与 provider 同规则三处齐改 |
| 同上 `_AssistantAvatar` 分发（957） | B+加支 | 保持 `isDeepSeekHarness` 委托鲸标；host 走既有头像/emoji/首字母 | 同上 |
| 桌面 `assistants_pane.dart`: hasHarness 门控（15） | B 双门控 | 保持；新增平行 host 门控 | 同移动 |
| 同上 ensureChecked 过滤（23） | B | 保持；新增 host 平行回调 | 同移动 |
| 同上 cardFor onTap（78） | C | harness→设置；host→`openCodingAgentSettings`；local→桌面弹窗 | — |
| 同上 分组区 onTap（152） | C | 同 78 三路 | 两处都改（原清单强调） |
| 同上 connected（898） | C 双数据源 | 双 provider 或 | 同移动 |
| 同上 copy 图标（945） | A | `!isRemoteAgentHost` | host 无 copy 图标 |
| 同上 delete 预检（957） | A | `!isRemoteAgentHost && …` | 同移动 |
| 同上 副标题（993） | C | 同移动 479 | — |
| 同上 `_AssistantAvatarDesktop`（1036） | B+加支 | 保持 harness 鲸标委托；host 走既有分支 | 同上 |

## §2 无谓词等价检查点

| # | 处置 |
|---|---|
| 1,2,4,6（current/orphaned/resolve/delete 回落链） | 形状不变：过滤谓词统一后自然取不到 host；`?? _assistants.firstOrNull` 退化回落保留，注释声明 remote 指针在内（仅供名/头像展示，与 harness 既有 deliberate arrangement 同口径） |
| 3 `_ensureOrphanedAssistant` 不对称 | **已收口**：存盘 orphaned id 命中行若 `isRemoteAgentHost` 则不采用、回落 `_firstChatAssistant`（与 current 恢复对称） |
| 5 `ensureDefaults` | 不改（空列表才触发，低风险，清单已列明） |
| 7 删除下限三实现 | provider + 移动 + 桌面三处齐改并互相对照 ✓ |
| 8 `ChatOwnersProvider._reconcile` | 不动（已核查照常排序，host 天然进 owners 排序/侧栏/拖拽） |
| 9 copy 三层门控 | UI 两层收口（菜单 + 设置两页）；`AssistantCopyService` 无 kind 检查保持（内部合法复制路径不受影响，入口不再 offered 给 remote 行） |
| 10 host 版 `hasCodingAgentHostConnection` 分流 | 以 `host != null && host.hasTransports` 实现于 `coding_agent_navigation.dart` 的 `openCodingAgentForAssistant`（未配对→配对页；已配对→设置页，P3 后已配对→工作台须在此一处改） |
| 11 全仓 `.kind` 直接比较 | 维持：除定义/`fromJson` 外无散落判据 |

## 测试侧

| 文件 | 处置 |
|---|---|
| `assistant_provider_harness_test.dart` | 保留独立（harness 不变量）；P2 新增 host 镜像用例（见 `assistant_provider_coding_agent_host_test.dart`） |
| `assistant_harness_test.dart` | 保留独立；P2 新增 host 模型用例（见 `assistant_coding_agent_host_test.dart`，含 Kelivo pin） |
| `harness_settings_page_test.dart:65` 替身 | **A 已改**：`chatAssistants` 过滤改 `!isRemoteAgentHost`，与生产口径一致 |
| e2e harness 过滤 | 保留独立；host e2e 留 P3+ |

## 新增面（P0 表外）

- `CodingAgentHostProvider`（`HostPhase{unknown,connecting,connected,failed,needsUpgrade,needsAuth}` 与 harness 同形）：探活/懒连接/指纹失效/forget 时删设备本地密码。
- `CodingAgentConnectionFactory`：传输解析（relay protected 握手、direct ws、tailcat 环回、local unix/tcp）+ hello auth 解析（密码 override→本地存储；local 每次现读 `local-credential`）。
- `CodingAgentHostSecretsStore`：`<support>/coding_agent/host-secrets.json`，密码不进 payload/备份/同步（D2 守卫测试见模型测试）。
- 两处新建菜单第四项（移动+桌面，`Keys: coding-agent-create-item`，图标 `Lucide.Monitor`）。
- `main.dart` 注册 `CodingAgentHostSecretsStore` + `CodingAgentHostProvider`（隧道池共用 harness 的 `HarnessTailcatTunnels` 单例）。

## 有意保留的旧行为（非回归）

- harness 全部路径字节级不变（探活、鲸标、设置页、WebUI）。
- `currentAssistant`/`resolveConversationAssistant` 在「列表没有任何聊天助手」时退化回落到首行（可能是任一 remote 指针）——既有 deliberate arrangement，host 与 harness 同口径，不新增守卫。
