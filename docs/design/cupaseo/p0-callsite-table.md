# P0-5：`isDeepSeekHarness` 调用点分类表

> Cuplivo × Paseo（Coding Agent Host）P0 勘察交付物。只读结论，不含代码变更。
> 前置：`docs/design/cupaseo/plan.md` §3.5（`:130-136`）要求与 harness 完全对称的守卫，
> 并逐处审视每个 `isDeepSeekHarness` 调用点——本文即该 blast-radius 清单。

## 计数口径（先对账）

`grep -rn isDeepSeekHarness lib test integration_test --include='*.dart'` 共 **49 行**命中：

- 减定义行 1：`lib/core/models/assistant.dart:100`（`bool get isDeepSeekHarness` 本身）。
- `lib/core/providers/assistant_provider.dart:750-751` 是**同一条删除下限守卫**内的两次求值
  （先判被删者、再数剩余者），合并计为 1 处逻辑调用点。

49 − 1 − 1 = **47 处逻辑调用点**，与 plan 所述一致。其中 `lib/` 33 处、test 12 处、integration_test 2 处。

行号以工作树 HEAD `142813f39` 为准，P2 落地时行号可能漂移，**以符号名定位**为准。

## 分类定义

| 类 | 含义 |
|---|---|
| **A 改统一谓词** | 语义是「是不是聊天助手 / 能不能拥有会话 / 是不是远端指针宿主」，与远端种类无关。改为 `isRemoteAgentHost`（`deepSeekHarness ∪ codingAgentHost`），见文末谓词定义。 |
| **B 保留独立判断** | 语义绑定 harness 专属机制（探测、凭据字段、鲸标、页面）。统一会把 codingAgentHost 喂给 harness 专属通道，必须保持 `isDeepSeekHarness`（必要时并排加 `isCodingAgentHost` 分支）。 |
| **C 分流（独立判断）** | UI 入口/路由分发：第一道门可统一，但目标页/数据源/文案必须按 kind 分流。单用谓词替换必然出错。 |

## 谓词定义建议（P2 实施时，供 lead 确认）

```dart
bool get isDeepSeekHarness => kind == AssistantKind.deepSeekHarness;   // 保留不变
bool get isCodingAgentHost => kind == AssistantKind.codingAgentHost;   // 新增
bool get isRemoteAgentHost => isDeepSeekHarness || isCodingAgentHost;  // 新增，显式并集
```

不建议写 `kind != AssistantKind.local`：显式并集保证「再加第三种 kind 时编译器/评审能发现
守卫清单需要重审」，而 `!= local` 会把新 kind 静默当远端。

---

## 1. 生产代码（33 处）

### 1.1 `lib/core/providers/assistant_provider.dart`（8 处）—— 全部 A

| 行 | 位置 | 当前语义 | 结论 | codingAgentHost 的变化 |
|---:|---|---|---|---|
| 40 | `chatAssistants` getter | 过滤掉 harness，名单外不可拥有会话 | **A** | host 被排除出聊天助手名单，不能新建/拥有会话（plan §3.5 对称守卫） |
| 43 | `_firstChatAssistant` | 第一个非 harness 助手，会话回落首选 | **A** | host 不再是回落候选；仅剩 host 时返回 null，走后续 `?? _assistants.firstOrNull` 退化回落（见 §2 检查点） |
| 48 | `currentAssistant` getter | 持久化 current 指向 harness 时拒绝服务该行 | **A** | currentAssistant 永不返回 host（除退化回落） |
| 138 | `_load()` 恢复 current id | 存盘 id 若指向 harness 则不恢复、回落首个聊天助手 | **A** | 若 id 指向 host 同样不恢复、回落 |
| 359 | `setCurrentAssistant()` | 选中 harness 直接 return（侧栏点 harness 只开 WebUI） | **A** | 选中 host 不改变当前聊天助手，只开工作台 |
| 383 | `resolveConversationAssistant` direct 分支 | 会话 owner 是 harness 时不直用 | **A** | owner 指向 host 时拒绝，回落 orphaned |
| 385 | `resolveConversationAssistant` orphaned 分支 | 恢复助手是 harness 时拒绝 | **A** | orphaned 已变 host 时同样拒绝 |
| 750-751 | `deleteAssistant()` 删除下限 | 仅当被删者非 harness **且** 非 harness 助手数 ≤1 时拒绝 | **A（双求值同改）** | 计数口径从「非 harness 数」变「非 remote 数」：host 不计入下限保护、可随时删，且不能充当「最后一个聊天助手」的兜底 |

### 1.2 `lib/core/providers/harness_connection_provider.dart`（3 处）—— 全部 B

| 行 | 位置 | 当前语义 | 结论 | codingAgentHost 的变化 |
|---:|---|---|---|---|
| 142 | `ensureChecked()` | 跳过非 harness；对有链接的 harness 懒探测 | **B 保留独立** | host 不进此循环；其连接由 `CodingAgentHostProvider` 自探。误改统一会把 host（无 `harnessUrl`）喂给 harness probe，必判 failed 并把错误放大到列表在线点 |
| 167 | `_prune()` 的 live 集合 | 只把 harness 行计为存活，过期探测答案剪除 | **B 保留独立** | host 状态由其 provider 自剪；此处保持 harness-only |
| 186 | `_prune()` 的 live tailcat 地址 | 收集 tailcat 模式 harness 的地址供隧道剪枝（条件含 `harnessConnectionMode == tailcat && hasHarnessConnection`） | **B 保留独立** | host 无此字段语义，不参与 harness 隧道剪枝 |

### 1.3 `lib/features/home/pages/home_page.dart`（1 处）—— C

| 行 | 位置 | 当前语义 | 结论 | codingAgentHost 的变化 |
|---:|---|---|---|---|
| 1149 | `_handleOpenOwner()` | 侧栏点 harness 行：先收抽屉再 `openHarnessForAssistant`（已配对开 WebUI / 未配对开设置页），不走 `openOwner` 开会话 | **C 分流** | 第一道门改 `isRemoteAgentHost`，分支内按 kind 分：harness 不变；host → `CodingAgentWorkbenchPage`（未配对先开配对页，需 host 版 `hasCodingAgentHostConnection` 分流，对称 `openHarnessForAssistant`）。「先收抽屉再推路由」两边共用 |

### 1.4 `lib/features/home/widgets/assistant_avatar.dart`（1 处）—— B/C

| 行 | 位置 | 当前语义 | 结论 | codingAgentHost 的变化 |
|---:|---|---|---|---|
| 29 | `AssistantAvatar.build` | harness 恒画鲸标 `DeepSeekHarnessIcon`（注释：产品标识，非头像选择） | **B 保留 + 加支** | host **不能**画鲸标：改为 `switch (kind)` 三路，host 画宿主标（plan §6.1 新增菜单的 Lucide 字形同源）或首字母。此行谓词保持 `isDeepSeekHarness`，另加 `isCodingAgentHost` 分支 |

### 1.5 `lib/features/home/widgets/assistant_entry_actions.dart`（1 处）—— C

| 行 | 位置 | 当前语义 | 结论 | codingAgentHost 的变化 |
|---:|---|---|---|---|
| 41 | `openAssistantSettings()` | harness 的「编辑」进连接页（全平台无桌面弹窗）；local 进编辑页/桌面弹窗 | **C 分流** | 「编辑」对 host 进配对/连接设置页，对 local 不变；不得进 `AssistantSettingsEditPage` |

### 1.6 `lib/features/assistant/pages/assistant_settings_page.dart`（移动，10 处）

| 行 | 位置 | 当前语义 | 结论 | codingAgentHost 的变化 |
|---:|---|---|---|---|
| 65 | `hasHarness` 门控 | 列表无 harness 时从不读 `HarnessConnectionProvider` | **B（双门控）** | 保持 harness 门控独立；新增平行的 `hasCodingAgentHost` 门控读 host provider。误统一：只有 host 时误读 harness provider、host 行永远无答案 |
| 267 | `_scheduleHarnessProbes()` 过滤 | 每帧至多一次，把 harness 行交给 `ensureChecked` | **B 保留独立** | host 不在此探（plan §5.1 懒连接：仅打开工作台/有订阅时建连），触发点另置 |
| 416 | `connected`（在线点） | `isDeepSeekHarness && connections.isConnected(id)`，数据源是 harness provider | **C 双数据源** | 在线点展示可复用（`HostPhase` 与 harness 同形，plan §5.1），但数据源不可统一：host 行读 host provider 的相位 |
| 423 | 卡片 `onTap` | harness → `openHarnessSettings`；local → 编辑页 | **C 分流** | host → 配对/连接设置页 |
| 452 | `crossAxisAlignment` | harness 行居中（副标题恒为远端说明、无 prompt 预览），local 顶对齐 | **A 改统一** | 纯布局：host 无 prompt 预览，同理居中；无语义风险 |
| 479 | 副标题文案 | harness 显示 `assistantHarnessRemoteSubtitle`，local 显示 prompt 预览/占位 | **C 拆分文案** | 门可统一，文案须按 kind 分：host 需新 ARB key（远端宿主说明，四语言）。不改则 host 显示空 prompt 占位符（误导） |
| 519 | Slidable `extentRatio` | harness 0.3（仅 delete），local 0.6（copy+delete） | **A 改统一** | host 与 harness 同样只有 delete，0.3 |
| 523 | copy 动作门控 `if (!isDeepSeekHarness)` | 远端指针不复制成第二个聊天助手（注释明言） | **A 改统一**（见 §2 检查点 9） | host 行无 copy：复制会带走凭据字段（harness 的 token/host 的 transports），同样不可复制 |
| 576 | delete 下限 UI 预检 | `!isDeepSeekHarness && chatAssistants.length <= 1` 时拦下并提示 | **A 改统一** | 前半句须同步改统一，否则删 host 时被误拦（provider 本身会放行，属 UX 误拦）；后半句 `chatAssistants` 改统一后自动正确 |
| 957 | `_AssistantAvatar` 分发 | harness 委托 `AssistantAvatar`（鲸标），其余走头像/emoji/首字母 | **B 保留 + 加支**（同 1.4） | host 走新增宿主标分支，谓词保持独立 |

### 1.7 `lib/desktop/setting/assistants_pane.dart`（桌面，9 处，与 1.6 同构）

| 行 | 位置 | 当前语义 | 结论 | codingAgentHost 的变化 |
|---:|---|---|---|---|
| 15 | `hasHarness` 门控 | 同移动 65 | **B（双门控）** | 新增平行 host 门控 |
| 23 | `ensureChecked` 过滤 | 同移动 267 | **B 保留独立** | 同上 |
| 78 | `cardFor` 的 `onTap` 三目 | harness → `openHarnessSettings`；local → 桌面弹窗 | **C 分流** | host → 配对/设置页 |
| 152 | 分组区分离列表的 `onTap` 三目 | 同上（分离布局第二处） | **C 分流** | **两处必须都改**：漏改 152 则 host 在分组区打开聊天编辑弹窗 |
| 898 | `connected`（在线点） | 同移动 416 | **C 双数据源** | 同移动 416 |
| 945 | copy 图标门控 | 同移动 523 | **A 改统一** | host 无 copy 图标 |
| 957 | delete 下限 UI 预检 | 同移动 576 | **A 改统一** | 同移动 576 |
| 993 | 副标题文案 | 同移动 479 | **C 拆分文案** | 需新 ARB key |
| 1036 | `_AssistantAvatarDesktop` | 同移动 957 | **B 保留 + 加支** | 同 1.4 |

**小计核对**：1.1 八 + 1.2 三 + 1.3/1.4/1.5 各一 + 1.6 十 + 1.7 九 = **33 处**。✓

---

## 2. 无 `isDeepSeekHarness` 字面量的等价检查点（P2 必查）

下列位置不含该谓词、却实质承担「聊天助手资格」判定。统一改造时最易漏。

| # | 位置 | 现状语义 | P2 处置建议 |
|---:|---|---|---|
| 1 | `assistant_provider.dart:52-55` `currentAssistant` 回落 | `_firstChatAssistant ?? _assistants.firstOrNull`：无任何聊天助手时返回首行（可为 harness），注释自承 deliberate arrangement | 决策点（建议 lead 定）：host 与 harness 同等对待此退化回落（仅供名/头像展示），保持回落链形状；回落对象经统一谓词过滤后取不到才拿 `firstOrNull`，形状天然兼容，**不加新守卫**，但须写注释声明 host 在内 |
| 2 | `assistant_provider.dart:141-142` `_load()` current 回落 | 同上式 `_firstChatAssistant?.id ?? _assistants.firstOrNull?.id` | 同 #1：可持久化指向 host 的 current id；与 #1 一并决策、一并注释 |
| 3 | `assistant_provider.dart:155-158` `_ensureOrphanedAssistant()` | `(savedId 命中行)?.id ?? _firstChatAssistant?.id ?? firstOrNull`：**对存盘 orphaned id 无 kind 校验**（与 `:138` 恢复 current 时有校验不对称）。orphaned 可直指 harness/host，仅靠 `:385` 二次守卫拦截 | **建议补对称守卫**：命中行若 `isRemoteAgentHost` 则不采用、回落 `_firstChatAssistant`。这是现存唯一不对称的等价检查点，P2 顺手收口（行为变化仅在损坏/跨版本存盘下） |
| 4 | `assistant_provider.dart:386` `resolveConversationAssistant` 末级回落 | `_firstChatAssistant ?? _assistants.firstOrNull` | 同 #1 |
| 5 | `assistant_provider.dart:205-206` `ensureDefaults()` | 仅列表为空时建默认助手并取 `first.id` 为 current，无 kind 校验 | 低风险（空列表才触发，现装机不可能带 host 行）；列明即可，不改 |
| 6 | `assistant_provider.dart:780-781` `deleteAssistant()` 后 current 回落 | `_firstChatAssistant?.id ?? _assistants.firstOrNull?.id` | 同 #1 |
| 7 | 删除下限的 UI 预检前半句 | 移动 `:576` / 桌面 `:957` 的行谓词 + `chatAssistants.length` | 已在 §1.6/1.7 表内：行谓词改统一（A），计数天然正确。单列提醒：这三处（provider 750-751、移动 576、桌面 957）是**同一规则的三个实现**，P2 须三处齐改并互相核对 |
| 8 | `lib/core/providers/chat_owners_provider.dart:95-102` `_reconcile()` | 用 `assistants.assistants`（全量含 harness）建 `available`，host 天然进入 owners 排序/侧栏/拖拽；`inOwnerOrder`（`:63-76`）同样 kind 无关 | **已核查：无需守卫**。plan §3.5 要求「ChatOwnersProvider 照常排序」，现状即满足，P2 不动、不加谓词。此条为「确认过、不是漏」 |
| 9 | copy 路径三层门控不一致（**现存缺口**） | 设置两页有门控（移动 523 / 桌面 945）；但 `assistant_entry_actions.dart` 的桌面菜单（`:109-116`）与移动菜单（`:224-227`）Copy 项**无条件显示**，对 harness 行亦然；`AssistantCopyService`（`lib/core/services/assistant_copy_service.dart`，全文件已扫）**无 kind 检查** | P2 须收口：入口菜单 Copy 项对 remote 行隐藏，或在 copy 服务/provider 层拒绝复制 remote。二选一由 lead 定（建议 provider 层一处拒绝 + 菜单隐藏双保险）。未逐行核 `copyAssistantWithScope` 本体（在 provider duplicate 逻辑内），落地时须核 |
| 10 | `lib/features/harness/harness_navigation.dart`（`openHarnessForAssistant`） | 以 `hasHarnessConnection` 分流「已配对开 WebUI / 未配对开设置页」 | host 需对称物：`hasCodingAgentHostConnection` + 工作台/配对页分流函数（新增面，非守卫缺失），供 §1.3/1.5/1.6:423/1.7:78,152 共用一处分流 |
| 11 | 全仓 `.kind` 直接比较 | 除定义与 `fromJson`（assistant.dart:627-631）外，`grep AssistantKind` 在 lib/ 仅余 doc 注释两处（`harness_settings_page.dart:26`、`harness_connection_provider.dart:14`），无散落的 `kind == AssistantKind.local` 等价判据 | 结论：除本文 47 处 + §2 回落链外无第二套判据，P2 不会漏谓词；真正的漏改风险在 §2 的无谓词回落链与 #9 |

另注：`assistant_provider.dart:750-751` 注释（`:747-749`）把不变量写死为「最低限度保留一个 local、harness 永远可删」，
P2 改统一谓词时须同步改注释语义为「保留一个聊天助手，remote 宿主永远可删」，
并把 `:574-575`（移动）/`:955-956`（桌面）的同义注释一并改（细节扫读确认，注释文本以落地时为准）。

---

## 3. 测试侧（14 处）

| 文件:行 | 当前语义 | 结论 | codingAgentHost 的变化 |
|---|---|---|---|
| `test/core/providers/assistant_provider_harness_test.dart:78` | 建 harness 后断言 `isDeepSeekHarness` 为真 | 保留独立 | 无变化；P2 新增 host 版断言（kind/`isCodingAgentHost`/`isRemoteAgentHost` 真值） |
| 同文件 `:113,155,176` | 三个场景下断言 `currentAssistant` 非 harness | 保留独立（测 harness 专属不变量） | 无变化；**须镜像新增 host 版**：current 永不 host、`setCurrentAssistant(hostId)` 拒绝、删除下限对 host 放行——§1.1 的 A 类守卫目前零 host 覆盖 |
| `test/core/models/assistant_harness_test.dart:20,49` | 工厂/`fromJson` 解出 harness 后谓词为真 | 保留独立 | 等 `isRemoteAgentHost` 定义落地后补 host 真值用例 |
| 同文件 `:31` | local 行谓词为假 | 保留独立 | 不变 |
| 同文件 `:135,141,148` | `copyWith` 清凭据/promote/demote 后谓词真值 | 保留独立 | 不变；host 的 `copyWith` 凭据清理（如新嵌套对象的 clear 语义）需对称用例 |
| 同文件 `:164` | 列表解码第 2 行为 harness | 保留独立 | P2 可扩为混合列表（local+harness+host）统一谓词计数用例 |
| `test/features/harness/harness_settings_page_test.dart:65` | 替身 `_InMemoryAssistantProvider.chatAssistants` 用 `!isDeepSeekHarness` 重写过滤 | **A：须跟随生产口径改 `!isRemoteAgentHost`** | 唯一一处测试替身镜像生产守卫：不改则替身与真实 provider 分叉，守卫失效会被替身掩盖 |
| `integration_test/e2e/harness_assistant_test.dart:132,353` | 过滤出 harness 行做 e2e 前置 | 保留独立 | 无变化；host e2e 另写、按 `isCodingAgentHost` 过滤 |

---

## 4. 结论汇总

- **A 改统一谓词：15 处**（provider 8 + 移动 452/519/523/576 四 + 桌面 945/957 两 + 测试替身 1）。
- **B 保留独立：23 处**（harness_connection 3 + avatar 三处 1.4/1.6:957/1.7:1036 + 门控双探 65/267/15/23 四 + 测试断言 11 + e2e 2）。
- **C 分流：9 处**（home_page:1149、entry_actions:41、移动 416/423/479、桌面 78/152/898/993）。

合计 15 + 23 + 9 = **47 处**。逐行归类以 §1/§3 表内「结论」列为准。

**lead 一句话结论**：47 处中聊天资格类守卫（provider 八处 + 设置页布局/copy/删除下限六处）统一改 `isRemoteAgentHost`，harness 专属探测/鲸标/凭据一律独立保留，入口路由与在线点/副标题必须按 kind 分流，且 `chatAssistants/currentAssistant/setCurrentAssistant/resolveConversationAssistant` 与删除下限之外仅存 orphaned 恢复（`assistant_provider.dart:155-158`）一处不对称等价检查点与 copy 菜单无门控一个现存缺口（`assistant_entry_actions.dart:109-116,224-227`），`ChatOwnersProvider` 经核查照常排序、无需改动。
