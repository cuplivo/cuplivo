# 示例插件 A｜先把真插件跑起来

## 问题

我把"示例插件"做成了 `cpl-hello`（计数器），而 issue 最初的要求是：
`ds-hu/dsh-personal-track`、`dsh-token-quota` 这两个**真插件**经适配后能跑。
v1 六个里我把它们推到了 v1.1，等于用玩具替代了真需求。

## 改什么

1. **`cpl-token-quota`**（对应 `dsh-token-quota`）：页脚显示 token 余额/用量，
   真读 `usage.summary` + `providers.balance`，按 60 秒刷新；
2. **`cpl-personal-track`**（对应 `dsh-personal-track`）：面板 + 存储 + 函数工具，
   记录并展示个人追踪数据，用它压 `storage` + `tools` + `panel` 三个面；
3. `cpl-hello` **保留**，但降级为"最小样例"，并在列表描述里写明它是给创作者看的模板；
4. 其余四个（new-words / abyss / checkers / mini-phone）按 v1 清单继续。

## 代价

- `usage.summary` 与 `providers.balance` 两个宿主能力必须现在就接上（本来就在 16 个能力里，
  但一直返回 `not implemented yet`）；
- 有两个真插件的代码量，比计数器大一个数量级。
