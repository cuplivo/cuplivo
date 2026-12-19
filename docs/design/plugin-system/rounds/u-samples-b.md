# 示例插件 B｜先把六个样例补齐

## 改什么

不优先做那两个真插件；按 v1 清单把六个样例依序做出来（token-ratio / new-words / abyss /
checkers / mini-phone），`cpl-hello` 保持不变；真插件仍留 v1.1。

## 代价

- issue 最初那两条"能跑"的要求继续欠着，而这正是验收时会先看的东西；
- 六个样例里有四个依赖尚未接线的能力（`events`、`theme.tokens`、`workspace`、`tools`），
  等于一边补样例一边补宿主，战线更长。
