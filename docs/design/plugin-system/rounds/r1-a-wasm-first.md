# 方案 A｜WASM 优先：先落真沙箱

> R1 唯一的区别是**第一个后端**。两案共用同一个 `PluginSandbox` 接口、同一套能力 JSON、
> 同一份插件写法（`plugin.json` + Lua 源码），所以选择可逆——换后端不换插件。

## 用户会看到什么

装插件、用插件的体验两案完全一样：设置→插件、页脚出现额度条、右键出现「查词」。

区别只有三处：

| | 方案 A |
| --- | --- |
| 安装包体积 | Android arm64 **+9.9 MB**、macOS arm64 **+7.8 MB**、Linux **+4.0 MB**、Windows **+2.6 MB**、iOS arm64 **+3.4 MB** |
| 首次构建 | 需要网络：Dart build hook 从 GitHub Releases 下载 wasmtime/wasmi 预编译库（校验 sha256） |
| 插件死循环 | 引擎能踩刹车；但 web 端**没有** fuel，只能靠超时 |

## 实际要落的东西

1. 依赖 `wasm_run` + `wasm_run_flutter`（MIT，2026-07 发布，160 pub points）。
2. 自己构建一次 `lua.wasm`：Lua 5.4.8 + 约 200 行 C shim（导出 `cpl_dispatch`，import 一个 `host_call`），
   用 wasi-sdk 编译成 wasm32，`--max-memory` 在编译期固定。产物 250–400 KB，作为 Flutter asset 提交，
   六个平台字节一致。
3. 每个插件一个 wasm 实例、一个执行体；请求 = 宿主写 JSON 进线性内存、调导出函数、读回 JSON。
4. 构建期新增一个工具链步骤（只在改 `lua.wasm` 时需要，用户永远不碰）。

## 代价

- **体积**：iOS 最轻（wasmi 解释器），Android arm64 最重（wasmtime）。压缩后仍显著。
- **供应链**：两个关键依赖都很年轻——`wasm_run` 54 次下载、单维护者、未验证发布者；
  运行时二进制不在 pub 里，而在 GitHub Releases，下载失败 = 构建失败。
- **刹车不统一**：同一条死循环在 wasmtime 与 wasmi 上消耗的 fuel 不同；web 端 `fuel()` 返回 null，
  也就是浏览器里**没有执行预算**，只能靠宿主超时。
- **内存上限不是宿主旋钮**：`ModuleConfig` 没有 maxMemory，必须编译进 `lua.wasm`。
- **风险集中但可控**：以上全部在一个 P0 探针里就能证伪（见下）。

## 适合

把「WASM 内存隔离开箱即用」当作 v1 的硬要求——插件进程崩了不会连带宿主，
将来「插件自带 wasm 模块」这条路是通的。

## 不做

- 不在 v1 支持插件自带 `.wasm`（只跑 Lua 源码）。
- 不承诺构建钩子离线可用；CI 需要能访问 GitHub Releases。
- 不为 web 端补执行预算（用超时兜底）。

## 探针闸门（一周内）

同一份 `lua.wasm` 在 **Windows、macOS、Android、iOS、Linux** 各跑通一次请求/响应往返；
记录冷启动与 10k 次调用耗时。**只要有两平台搭不起来**，就地切方案 B，不需要再开一轮。
