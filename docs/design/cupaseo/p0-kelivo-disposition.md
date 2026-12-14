# P0-6：harness 在 Kelivo 目标备份中的处置证据与 `codingAgentHost` 沿用结论

> Cuplivo × Paseo P0 勘察交付物。只读结论，不含代码变更。
> 任务：验证 `AssistantKind.deepSeekHarness` 在 Kelivo 目标备份/导出中的现有处置，
> 给出新 kind `codingAgentHost` 应沿用哪条结论（见 `plan.md:136`：按 harness 同一结论处理，不发明第二套规则）。

## 结论（先说）

**沿用 harness 的现行处置：不剥离、不新增 `BusinessEntityKind`、不进 `unreadableKindDispositions`。**
`codingAgentHost` 写成 `assistants_v1` 行 payload 内的嵌套字段，随行原样进入 Kelivo 目标归档（format 3）；
旧读者对其 `kind` 的容忍方式与 harness 完全一致——解析为 local（本机这侧 `fromJson` 的行为见证据 1，
Kelivo 读者同源代码，P2 须以 v1.3.8 标签树复核，见「待核项」）。
P2 只需补一条 payload 级 pin 测试（见文末「P2 动作」），**不得**动词汇表与处置表。

## 证据

### 1. `Assistant.fromJson` 对未知 `kind` 的容忍：回落 local，不拒读、不丢行

- `lib/core/models/assistant.dart:627-631`：`kind` 按名匹配 `AssistantKind.values`，匹配不到回落 `AssistantKind.local`。
- `lib/core/models/assistant.dart:633-637`：`harnessConnectionMode` 同模式，未知值回落 `publicLink`。
- `lib/core/models/assistant.dart:603-607`（`_nonEmptyHarnessUrl`）、`:611-617`（端口钳制）：
  harness 凭据字段缺失/空白/越界时归一化（`null`/默认端口 `kHarnessTailcatDefaultPort`），从不抛错。
- 测试锁定该语义：`test/core/models/assistant_harness_test.dart:53` 起「absent or unknown kind is a local assistant」
  （含 `kind: null`（`:59`）与未知字符串用例（`:67` 附近））；
  `:249-261`「unknown transport falls back to link mode instead of losing the row」（`'carrier-pigeon'`）。

含义：旧 build（无 `deepSeekHarness` 枚举值时同理）读到 harness 行 → 降级为普通 local 助手，行保住、凭据字段被忽略。
新 kind 沿用同一容忍路径即可。

### 2. Kelivo 目标导出不剥离 `assistants_v1` 内部任何字段（含 `harnessUrl`/`harnessTailcatAddress`）

- `lib/core/models/backup_target.dart:158-159`：`KelivoVocabulary.v1_3_8.entitySourceKeys` 含 `'assistants_v1'`
  （v1.3.2 恒定表 `:88` 同）。
- `lib/core/database/kelivo_vocabulary.dart:18-21`：`unreadableEntitySourceKeys` 只按**实体 kind 粒度**计算不可读集；
  `assistants_v1` 可读 ⇒ assistant 实体不在不可读集。
- `lib/core/services/backup/data_sync.dart:3818,3826`（`exportBusinessSettingsFrom`）：导出过滤只有
  `withoutUnreadableEntityKeys(...)`，作用于 `settings.json` 的 key 与清单的 `businessEntityRowIds` 两张**映射表**，
  不下钻 `assistants_v1` 的值（助手 payload 列表）。
- `lib/core/database/backup_portability.dart:37-71`：`portable()` 对 assistant 行只做一件事——
  linked workspace 的 `defaultWorkspaceId` 摘除（`_withoutLinkedDefault`，`:63-71`）；无 harness 字段处理，harness 行原样通过。
- `lib/core/database/backup_portability.dart:211-243`（`_dropUnreadableKinds`）：只删不可读 kind 的
  `extension_entity_rows` 行并剥对话 link；assistant 实体不在其列，助手行不删。
- 全仓核查：在 `lib/core/services/backup/`、`backup_portability.dart`、`kelivo_vocabulary.dart`、
  `backup_target.dart` 中 grep `harnessUrl|harnessTailcat|deepSeekHarness` **零命中**——即不存在任何剥离实现；
  `harnessUrl`（含 launch token）与 `harnessTailcatAddress`（注释明言 capability secret，
  `lib/core/models/assistant.dart:90-92`）随 `assistants_v1` payload 原样进入 Kelivo 目标归档。
  这是 harness 的既成处置，`codingAgentHost` 按同一结论：payload 内的 transports（含 tailcat 地址）旅行、
  daemon 密码不进 payload（存设备本地，`plan.md:134` D2），故无第二套剥离规则可发明。

### 3. 词汇表与 pin 测试的粒度：管实体 kind，不管道内枚举

- `lib/core/database/kelivo_vocabulary.dart:61-87`：`unreadableKindDispositions` 仅三项
  （`group_chats_v1`、`compression_templates_v1`、`compression_recipes_v1`），均为**新增实体 kind** 在 Kelivo 无对应物时的处置。
- `test/core/database/kelivo_vocabulary_test.dart:28-40`：pin 测试断言「不可读集 ≡ 处置表键集」；
  `:72-89` 断言本 build 写出的 entity source keys 减 pinned 词汇后恰剩上述三项。
  assistant 是 v1.3.8 词汇内的既有 kind，行内新增枚举值**不触发**该 pin——加 disposal 条目反而会与 `:72-89` 的差集断言冲突。
- `lib/core/database/kelivo_vocabulary.dart:96-102,109-120`：处置表的副产品是「必须能删行/必须声明对话 link」，并以抛错收口；
  assistant 行既无 extension 存储行、也无对话 link（host 助手永不拥有会话，见调用点表 §1.1），
  塞进处置表无物可删、只会制造半剥离矛盾。

## 对 `codingAgentHost` 的明确判断

1. **存储**：不新增 `BusinessEntityKind`、不新增 `BusinessKeyRegistry` 行（延续 `plan.md:135`）；
   `AssistantKind.codingAgentHost` + 嵌套 `CodingAgentHost` 值对象进 `assistants_v1` payload（对称 harness 的平铺字段先例，`assistant.dart:76-98`）。
2. **Kelivo 目标处置**：沿用 harness——归档照写（format 3，schema 仍 8）、字段不剥、
   不入 `unreadableKindDispositions`、不改 `KelivoVocabulary.v1_3_8`。
3. **旧读者后果（与 harness 同）**：Kelivo build 把 host 行读成 local 助手（凭据/endpoint 字段被忽略，非聊天字段走默认），
   不拒归档、不丢行、不留悬空对话 link（host 在 Cuplivo 侧无会话）。用户在 Kelivo 侧得到一个无模型配置的普通助手行——
   harness 已接受的同一代价，不为 host 发明第二套。
4. **凭据边界沿用 harness 例外**：tailcat 地址一类 capability 值随 payload 旅行（harness `harnessTailcatAddress` 先例，
   `assistant.dart:90-92`「stored but never rendered back」）；daemon 密码按 plan D2 只存设备本地、payload 仅 `passwordRequired` 布尔——
   此条使「不剥离」结论仍然安全（旅行的只是地址/公钥级信任锚，无密码）。

## 待核项（P2 补 pin 时一并锁定，不阻塞本结论）

> 本节如实标注本次未直接核验、P2 必须补证的两点；lead 已指示不无限深挖，故不阻塞结论。

- **Kelivo v1.3.8 标签树 `Assistant.fromJson` 的未知 kind 行为**：本结论以本仓同源代码（证据 1）推断。
  P2 应用 `git show 885be3b2e:lib/core/models/assistant.dart` 核对 toJson/fromJson 形态，
  并把「`kind:'codingAgentHost'` → local」写成 pin 测试（四语言无关、纯模型层）。
- **未知 payload 字段透传**：Kelivo 读者以 `as` 收字段（本仓形态见 `assistant.dart:624` 起逐字段读取）；
  若 Kelivo 侧对多余 key 有严格校验，本结论第 2 条需复核——但 harness 字段已在现行 Kelivo 目标归档中旅行且无回归记录，
  风险评级低。P2 pin 测试应覆盖「导出归档含 `kind:'codingAgentHost'` 的 payload」一项断言。

## P2 动作清单（仅测试，不动词汇表）

1. 模型层 pin：`Assistant.fromJson({'kind':'codingAgentHost', …})` 旧形态回落 local（复刻证据 1 的 unknown-kind 用例形态）。
2. 导出 pin：Kelivo 目标导出后 `assistants_v1` payload 中 `codingAgentHost` 嵌套对象原样保留，且归档 formatVersion=3。
3. 确认 `test/core/database/kelivo_vocabulary_test.dart:72-89` 差集断言**不变**（仍恰三项）——断言不变即证明未误加实体 kind。

**一句话结论**：harness 在 Kelivo 目标备份中是「整行旅行、字段不剥、旧读者降级为 local」（`assistant.dart:627-631`、`backup_target.dart:158-159`、`data_sync.dart:3818,3826`、备份目录内零剥离命中），`codingAgentHost` 完全沿用此条——不新增实体 kind、不进处置表、不改词汇表，仅补一条 payload 级 pin 测试。
