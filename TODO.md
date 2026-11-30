# TODO

## 版本与更新

- [x] 安装时写 `.install.json`（来源、版本、代码摘要）
- [x] `PluginCatalog.isModified` / `installedVersion`
- [x] 列表行「更新」按钮 + 有改动时的确认对话框
- [x] ARB 文案（7 语种）
- [x] 测试：改过 / 没改过 / 改 data 不算改
- [x] 详情页显示可更新

## 样例插件

- [x] `cpl-hello`、`cpl-token-ratio`
- [x] `selection.actions` 槽位挂进快捷工具条（U 已定：直接放入）
- [x] `cpl-new-words` 生词本（选中 → 记录 → 面板复习）
- [x] 结果浮层：桌面对话框 / 移动端底部卡片（U 已定）
- [x] 第 17 个能力 `llm`：宿主侧与门控就位
- [x] 重编 `lua.wasm`（wasi-sdk 25，已用另一 worktree 里的工具链编好并钉住哈希）
- [x] 模型按角色声明 + 用户绑定 + 插件管理页 UI
- [x] 安装同意卡补一行“会使用模型：<角色>”
- [ ] `cpl-chinese-checkers` / `cpl-abyss` / `cpl-mini-phone`（各自槽位先挂）

## 同步

- [x] 实体 kind、family、`plugin-dir` blob、行写入、仅本机、协议 12
- [x] 两引擎端到端测试（并修出三处发送端未带 `pluginHashes` 的真实缺口）
- [x] 确认业务行删除的传播语义（对端卸载不会删除本机文件夹，已加测试钉住）
- [x] 行里的 `dirHash` 会变旧，改由刷新时重算并重发行

## 已知缺陷

- [x] `stop()` 与启动中的 `_starting` 竞争（代际计数 + 测试）
- [x] 账本 60 KiB 上限后静默停记（改为按天分片，摘要累加）
- [x] guest 内存无上限（wasd 不提供上限，改为每次派发后的 64 MiB 看门狗）
- [x] `recordKey` 声明了但合并器不读（按 key 合并 + `recordClock` 决胜，对称）

## 收尾

- [x] 推送 `feat/plugin`（origin/feat/plugin，PR 待开）
- [x] `CONTEXT.md` 补插件一节
