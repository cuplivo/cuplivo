# B″ — 把「这台设备的运行状态」从 provider 行里拿出去

## 查清楚之后，问题换了个说法

我原来以为 provider 行被「聊天流量」反复重盖。查完发现不是：`api_key_manager.dart:161-187` 的 `updateKeyStatus` 在**整个仓库没有任何调用者**，`roundRobinIndex` 只读不写。真正会重盖这一行的是四类**这台设备自己的运行状态**：

| 触发 | 写进去的字段 | 频率 |
| --- | --- | --- |
| OAuth access token 过期后的刷新 `provider_oauth_service.dart:363-404` | `oauthCredentials` | 每次请求，token 一过期就写 |
| token 被拒 `markLoginRequired:406-424` | `requiresLogin` | 被拒时 |
| 学到上下文窗口 `rememberContextWindow`，响应、超限报错、压缩三处都会走 | `learnedContextWindows` | 常见 |
| 手动「测试密钥」`providers_pane.dart:4117`、`multi_key_manager_page.dart:1142` | 每个 key 的 `usage`/`status`/`lastError` | 用户点按钮时 |

而这一行的 payload 就是 `ProviderConfig.toJson()`（`settings_provider.dart:8516-8523`，含 `learnedContextWindows`、`oauthCredentials`），同步时**没有任何剥离**。

所以这行的 `updated_at` 早就不表示「用户改了这个 provider」了——它表示「这台设备最近一次碰过它」。baseUrl 只是被卷进去躺枪：**PC 改的是配置，手机盖的是运行状态，两者共用一行一个时钟。**

顺带一个更该管的：**OAuth 凭证正在被同步**。两台设备共用同一个 refresh token，谁先刷新，谁就可能让对方失效（是否轮换取决于供应商）；而凭证本来就是设备绑定的东西。这一条无论合并做不做都该改。

## B″ 改什么

1. **把设备状态搬出这一行**：`oauthCredentials`、`requiresLogin`、`learnedContextWindows`、每个 key 的 `usage`/`status`/`lastError`，从 `ProviderConfig` 的**同步行 payload** 里移走，落到 `BusinessKeyRegistry` 已知的 `KeyPolicy.deviceLocal` 键上（这套机制今天已经在用：`business_settings_router.dart:571-682` 一长串 deviceLocal 行）。
2. **同步行只剩配置**：baseUrl、密钥、模型、组、参数——用户改什么就在里面，时钟只跟着用户编辑走。于是整行 LWW 重新变成**正确**的语义：谁最后改了配置谁赢，两台设备同时改同一个 provider 才有一方输，而那本来就是一行一个对象的宿命。
3. **A 的回执诚实照做**：真正「两边都改了同一行」时，被拒的一方要看得见、下一轮要重试。
4. **同类问题按各自的源头修，不靠合并**：
   - `plugin` 行每次启动都重写 `installedAt`/`updatedAt`（`plugin_provider.dart:940-964`）——已经决定在 #1168 那条线上停掉，不需要合并；
   - `skill` 的 `useCount`、`workspace` 的 `lastUsedAt`、`mcpServer` 的 `tools`/`oauth` 是同一类「设备自己碰的」，要不要搬出去各自另议，但形状已经由第 1 步给出。

## 结果

- OAuth 刷新、学到窗口、测密钥都**不再移动配置行的时钟**；PC 的 `baseUrl` 在下一次同步正常落到手机上。
- 不会有两台设备共用一个 refresh token。
- 不需要合并机制、不需要在 checkpoint 里存 base、不需要新协议版本。
- 代价（明说）：学到窗口不再跨设备共享（各自学）；凭证本来就是各设备各登一次；恢复备份后需要重新登录。

## 与「合并」方案的差别

合并（B⁴）保留这些字段在行里，用「上次一致值」做三方合并，代价是 checkpoint 存 base、kind 表加合并函数、时钟规则要钉死，而且**仍然会把 OAuth 凭证同步给对端**——那是它修不掉的一条。

## 这一版明确不做

- 不给任何 kind 加合并函数。
- 不动同步协议版本（payload 里少几个键，旧对端读到未知键忽略即可；两端本来就要一起升）。
- 不动 `worldBook` 之类的列表合并。

## 代价

- `ProviderConfig` 的序列化要拆：进备份/进行的东西和留在本机的分开；已有 JSON 里的值要迁移到新键（一次性）。
- `BusinessKeyRegistry` 加四到六行 deviceLocal，并让「删除的键」在旧数据里也被清掉。
- 测试：OAuth 刷新后 provider 行的 `updated_at` 不变；对端的 baseUrl 能应用；凭证不再出现在同步的 payload 里；恢复备份后 `requiresLogin` 为真而不是带着别人的 token。
