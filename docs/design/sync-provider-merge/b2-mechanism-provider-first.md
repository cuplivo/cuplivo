# B′ — 机制做成通用的，第一版只有 provider 用

## 先回答「推广还是特例」

三件事分开看：

1. **缺陷是通用的。** 18 种 business 行都是「一行一份 JSON + 一个墙上时钟」（`business_data.dart:24-108`），判定只有一条：整行比时间（`sync_merge.dart:405-417`）。所以任何一行都可能被「另一个字段的写入」压掉。
2. **但「值得合并」不是通用事实。** 一根行要不要按字段合并，取决于它**是不是一份有独立写入者的文档**：
   - 谁的字段会被**程序自己**改写（用户在别的页面什么都没动），那这一行就会无端变得「更新」；
   - 谁的字段只在**用户打开那个表单改它**时才变，那整行比时间就是对的语义——一行就是一个对象，后改的那个人赢，符合直觉。
3. **所以：机制进 `BusinessEntityKind` 那一处，实现只给 provider。** apply 路径里不出现 `if (kind == provider)`——那是特例；表里没有合并函数的 kind 保持今天的行为。这既是「规则只有一个收口」，也不做没有实现者的抽象。

## 哪些行是「文档」——候选与判据

判据（三条同时成立才值得合并）：

- 一行里**多个字段各有自己的写入时机**；
- 有**用户不参与**的写入者会重盖整行的时钟；
- 不合并时，丢的是**用户改过的另一个字段**，而且没有可见提示。

| kind | 现状 | 判断 |
| --- | --- | --- |
| `provider` | 行里既有用户改的 `baseUrl`/`apiKey`，也有运行期写进去的 `usage.totalRequests`、`keyManagement.roundRobinIndex`（`business_settings_router.dart:2673-2707` 的校验表就是它们的白名单），还有聊天时学到的 `learnedContextWindows`（`settings_provider.dart:3933-3961`） | **本轮合并**：程序写入最频繁，用户编辑最容易被打掉 |
| `assistant` | 一份助手配置，里面可能也有用量/最后使用时间 | 次优先：先确认它是否有程序写入者，再决定 |
| `mcpServer` / `searchService` / `ttsService` | 连接配置 + 状态/最后使用 | 候选：状态字段是程序写的，但状态丢一次不痛，等有实测丢数据再说 |
| `worldBook` | 条目列表，两台设备各加不同条目 | 候选，但它是**列表合并**不是字段合并，规则不同，单独做 |
| 其余（`quickPhrase`、`assistantMemory`、`memoryEntry`、`instructionInjection`、`assistantTag`、`userProfileField`、`providerGroup`、`workspace`、`skill`、`plugin`、`groupChat`、`compressionTemplate`、`compressionRecipe`） | 一行就是用户在一个表单里编辑的一个对象 | **保持整行 LWW**：合并反而会让「我删掉的字段又回来」变成常态 |

## 机制长什么样

- `BusinessEntityKind` 多一个可选成员：这一 kind 的 payload 合并函数。为 null = 今天的整行 LWW。
- 合并函数的输入固定三份：**本地行、来行、base**；输出合并后的 payload 与它的时钟规则。只有注册了的 kind 才会去取 base。
- base = 上次双方一致的那份 payload。它落在本机 checkpoint 里：`SyncCheckpointEntry` 今天只有 `{u, d}`，给注册了合并的 kind 加一个可选的 `p`；旧文件没有 `p` 就是「没有 base」，退回整行 LWW，不炸。
- **A 的回执诚实照做**：没注册合并的 kind 被拒时，回执必须说实话、下一轮要重试——否则这次修的是 provider 一处，漏的是整条路。

## 这一版明确不做

- 不给任何第二个 kind 写合并函数。
- 不做列表合并（`worldBook` 要单独设计）。
- 不动同步协议版本：checkpoint 是本机文件，ACK 的新字段按「缺省即旧行为」处理。

## 代价

- `BusinessEntityKind` 多一个成员、apply 路径多一处「有合并函数就走它」的分派；其它 kind 的代码路径不变（这一点要有测试钉住）。
- checkpoint 文件格式加可选字段；`provider` 的 base 是一份配置 JSON（KB 级），只给注册的 kind 存。
- 合并后的时钟规则要钉死：接收方写入合并值、下一轮把它推回去、发送方按既有规则采用对方时钟，两边必须停在同一个值上。
- 测试：单边改、两方改不同字段、两方改同一字段、没有 base 的旧文件，以及「未注册的 kind 仍然整行 LWW」。
- `provider` 的 payload 里有 `apiKey`：合并只做键级搬运，不打印、不落日志。
