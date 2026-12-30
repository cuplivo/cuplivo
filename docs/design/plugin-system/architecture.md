# 插件系统：目标书（v2）

> 状态：**方向待定**（第 1 轮已定沙箱后端；后续轮见 `rounds/decisions.md`）。
> 出处：cuplivo/cuplivo#1126 与维护者评论的四条底线。
>
> v2 说明：v1 是按"从零设计"写的；读过试验分支
> `D:\Projects\.worktrees\089wkfcf\cuplivo-feat-exp-plugin`（`feat/exp-plugin`，已跑通）之后重写。
> 现在这份文档的立场是：**继承已经证明的东西，只设计缺的部分**。
>
> 本文只写**要什么**：目标、起点、底线、不变量、对外形状、验收、非目标。

## 1. 一句话目标

第三方写一个目录（`plugin.json` + `main.lua`），用户装上，就能改 Cuplivo 的界面、加 AI 工具、加面板；
**不需要重新编译 Cuplivo**，插件崩了也拖不垮 App。

## 2. 起点：试验分支给了什么

不是转述，是读代码与构建脚本得到的。

| 面 | 试验分支里已有的 | 本系统的处置 |
| --- | --- | --- |
| 运行时 | `wasd`（纯 Dart WASM 解释器）+ 自建 `lua.wasm`（Lua 5.4.7 + `bridge.c`，587 KB）；**每插件一个常驻 isolate** | **原样继承**，状态生命周期改常驻（轮 2d） |
| ABI | 导出 `cuplivo_alloc/dispatch/free/resp_len/version`；导入唯一自定义函数 `cuplivo.host_call`；JSON + 长度前缀 | **原样继承** |
| Lua 侧 | `bootstrap.lua`：自带 JSON、沙箱环境（无 io/os/package/debug）、`cuplivo.{log,http,store,providers,usage,clock,ui}` | **继承并扩展**（加槽位/动作/事件） |
| 清单 | `schema/id/name/version/api/runtime/entry/icon/ui/capabilities/http/tools/panel` 的严格校验 | **继承并扩展**（槽位、动作、主题、通知） |
| 能力 | 10 个：`tools panel settings storage http workspace providers usage background footer`；`grant` 加载时冻结 | **继承，新增按需** |
| 数据 | `PluginDataStore`：`<appData>/plugins/<id>/data/`，`.json/.txt/.md/.csv`，1 MiB/文件，512 文件，原子写、按 store 串行 | **原样继承**（handoff 称其为最强的一块） |
| 界面 | 11 节点面板树 + 原生渲染器（紧凑密度） | **弃用**：轮 2 改成统一到消息 GenUI |
| 工具 | 发布名 `plg__<id>__<tool>`，描述前置 `[plugin: …]`，`approval` 默认走现有审批 | **原样继承** |
| WebView | 每插件一个隔离 WebView，CSP 无 `connect-src`，`cuplivoBridge` 逐次能力检查 | **继承，包装方式待定** |
| 宿主数据 | `providers.list/balance`、`usage.summary`，密钥永不进沙箱 | **继承并扩**（会话用量、通知） |
| Creator | `assets/skills/plugin-creator/` | **继承** |

试验分支自己列出的**要替换**项，本系统照办：

1. 拆 `plugin_service.dart`（>1000 行）——本轮直接按职责拆成 5 个文件，不继承 god object。
2. 去掉宿主里的插件 id（`installTokenQuota`、`ds.hu.*` 判断）。
3. `Timer.periodic` 只在前台跑——对外措辞降级为"应用打开时刷新"，真后台另立阶段。

## 3. 四条底线，逐条变成可验收的口径

| # | 底线 | 验收口径 |
| --- | --- | --- |
| B1 | 不动 db schema，导出为 Kelivo 兼容格式不带未知字段 | drift schema 版本号不变；插件状态只在 `plugins/<id>/data/`；导出/备份/同步载荷里不出现插件字段 |
| B2 | 不需要用户重编译 Dart | 装插件 = 落文件 + 重新扫描；新增插件输出不改 `lib/` |
| B3 | Dart 不深度耦合插件 UI | `lib/` 里不出现任何 `cpl-*` 插件名；宿主只认槽位名与节点类型 |
| B4 | 随附 cpl- 样例，不耦合 dart | 9 个样例只用公开接口；至少 3 个分别证明"原生树""WebView""本地工具" |

## 4. 要守住的不变量

- **I1 无 Dart 扩展**：装、卸、启停、升级都不改 Dart；新增一种插件输出也不改宿主渲染代码。
- **I2 一个沙箱**：插件代码只在 WASM 里跑；宿主与它之间只有 JSON 与能力调用；插件拿不到宿主内存、
  文件、网络，除非经能力。`grant` 在加载时冻结，运行期不再信任 manifest 文件。
- **I3 一个槽位一个契约**：宿主固定槽位名与节点词汇；宿主只按槽位渲染，不认插件名。
- **I4 权限收口**：每次跨边界调用过同一个检查点；插件工具复用会话级 `ToolPermissionMode` 与逐次审批卡。
- **I5 数据出库**：插件状态只在文件系统；导出、备份、同步载荷里不含插件字段。
- **I6 失败隔离**：插件崩溃、超时、死循环不得拖垮界面或其它插件；**每插件一个常驻 isolate**，
  超时即杀、下次调用重建。插件之间互不影响；同一插件的两次调用共享内存（这就是 Lua 该有的样子）。
- **I7 生命周期确定**：禁用/卸载/退出按固定顺序 flush → close → 杀；不允许"清了但没写完"。
- **I8 数据版本可辨**：写盘带版本；读到不认识的版本不静默丢弃、不覆盖。
- **I9 解释器不抛给用户**：一个槽位渲染失败只让该槽位显示可读错误，不白屏、不弹栈。
- **I10 性能只在 AOT 下成立**：debug 构建的卡顿不是缺陷；CI 的性能基准只能在 profile/release 跑。
  （本机实测：常驻运行时首次建状态 ≈220 ms，**稳态每次 dispatch ≈95 ms（6 节点）**（前 50 次约 33 ms）；
  改回"每次新建状态"则是 249 ms/次。JIT 下 9–11 s。见 `runtime-measurements.md`。）

## 5. 名词表

| 词 | 意思 |
| --- | --- |
| **插件** | 一个目录：`plugin.json` + `main.lua` + 可选 `ui/`、`icon` |
| **清单** | `plugin.json`：id、名字、版本、能力、槽位贡献、工具、设置 schema |
| **内核** | 宿主内置的 `lua.wasm`；插件源码是**数据**，每次 dispatch 被 `load()` 一次 |
| **沙箱** | 每插件一个常驻 isolate + 一个常驻 Lua state；超时即杀，下次调用重建 |
| **能力** | 宿主暴露的 op（`store/http/providers/…`），受清单声明与用户授权约束 |
| **槽位** | 宿主界面上的固定锚点（页脚、消息更多菜单……），有固定名字与返回形状 |
| **节点树到 GenUI** | 插件返回一棵表，由随宿主发布的前置库转成 GenUI 源；宿主用消息同一套渲染器画（轮 2 / 2b 定） |
| **动作** | 槽位里的一行菜单项，点击回插件 |

## 6. 槽位表（主张，待 R2 定稿）

| 槽位 | 返回 | 锚点现状 | 谁要它 |
| --- | --- | --- | --- |
| `sidebar.footer` / `composer.header` / `composer.footer` | GenUI 源 | 侧栏底部；输入框上/下（后两者共用输入框测量子树） | cpl-token-ratio |
| `chat.message.actions` | 动作列表 | 两套字面量 sheet + 封闭枚举 | cpl-reading-mode |
| `selection.actions` | 动作列表 | `AppSelectionArea` 四份平台按钮表 | cpl-new-words |
| `composer.actions` | 动作列表 | `_buildResponsiveLeftActions` 的 `_OverflowAction` 列表 | cpl-qqbot |
| `settings.section` | GenUI 源 | 一个设置页要 4–6 处登记 | 全部 |
| `panel.page` | GenUI 源 / Web 页 | 试验分支已有独立面板页 | cpl-new-words、cpl-personal-track |
| `workspace` | WebView | 试验分支已有隔离 WebView | cpl-personal-track、cpl-mini-phone |
| `chat.webview` | WebView | `kelivo-web` 渲染路径已有 | cpl-chinese-checkers |
| `theme.tokens` | token 表 | 主题在一个闭包里拼装 | cpl-abyss |

**不开**：宿主任意 widget 树、任意路由、任意菜单项。

## 7. 能力表（主张，待 R2 定稿）

继承试验分支的 10 个：`tools panel settings storage http workspace providers usage background footer`。
新增候选（每个都要说清"谁要、强制点在哪"）：

| 能力 | 作用 | 谁要 |
| --- | --- | --- |
| `chat.read` | 读当前会话的消息与逐条用量 | cpl-token-ratio、cpl-new-words |
| `chat.write` | 拦截用户发出 / 追加助手回复 | cpl-qqbot |
| `events` | 订阅消息、生成、会话事件 | 全部 |
| `notify` | 本地通知 | cpl-personal-track |
| `secrets` | 命名空间化密钥（设备本地） | cpl-token-ratio |
| `theme` | 提交主题 token | cpl-abyss |

**不开**：子进程、任意文件系统、宿主 DB 直连、原生窗口。

## 8. 验收矩阵

| 场景 | 期望 |
| --- | --- |
| 装一个只有 `plugin.json` + `main.lua` 的目录 | 设置→插件里出现、可启用、槽位出现 |
| 声明了没授权的能力 | 调用被拒（`denied`），插件收到可读错误，界面不崩 |
| 插件死循环 | 该插件超时被杀，其它插件与界面照常 |
| 插件返回超预算的 GenUI 源 | 校验失败，槽位错误态，不白屏 |
| 卸载插件 | 槽位立刻消失；数据默认保留，可勾选删除 |
| 插件工具被 AI 调用 | 走会话级权限；拒绝时像内建工具一样给理由 |
| 导出/备份/同步 | 载荷里搜不到插件字段 |
| 两个插件同槽位 | 按清单顺序渲染，各自独立失败 |
| 升级插件 | 已授权能力保持；新出现的能力重新询问 |

## 9. 非目标

- 不做插件市场/远程仓库；v1 只做本地目录 + 内置样例。
- 不做任意 Dart/原生扩展，不做热重载 Dart。
- 不移植 DSH 的 per-plugin HTTP 服务器模型。
- 不承诺"应用关闭后后台运行"（措辞与实现都降级）。
- 不为旧格式留兼容层。
- 不改消息 GenUI 协议（`kelivo.native/1` 的组件集只做加法，另行决定）。

## 10. 阶段与判据

| 阶段 | 交付 | 判据 |
| --- | --- | --- |
| P0 继承 | 把试验分支的 manifest / store / runtime / tools / 内核构建配方移植过来并按职责拆分 | 现有插件测试全绿；宿主里没有任何插件 id；`lua.wasm` 可重编 |
| P1 槽位 | 槽位契约 + `sidebar.footer` / `composer.header` / `composer.footer` + 设置→插件列表 + 安装授权 | cpl-token-ratio 真机可用，页脚不出布局错 |
| P2 动作与工具 | 消息/选中/输入框动作槽位 + 工具审批 + 提示词 | cpl-new-words、cpl-reading-mode |
| P3 面与事件 | `panel.page`、`workspace`、`chat.webview`、事件、通知 | cpl-personal-track、cpl-mini-phone、cpl-chinese-checkers、cpl-qqbot |
| P4 主题与同步 | `theme.tokens`、cpl-abyss、同步 family | 9 个样例可装 |
