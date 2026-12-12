# GenUI 里的彩色文字：两条路

## 现状

`Text` 组件只有 `text` 与 `variant`（title/body/caption/mono），**没有任何颜色属性**。
`Badge` 有 `tone`（neutral/warning/success/danger），但它是一个带底色的胶囊。

已定稿的 footer 里"峰价"是**彩色文字**，用例跑不通。

## A｜给 `Text` 加一个 `tone`

```lua
{ type = 'Text', text = '峰价', tone = 'warning' }
```

- 取值与 `Badge` 完全一致（neutral / success / warning / danger），颜色取同一套语义色；
- 组件数不变（21），只是多一个可选属性；默认不传 = 现在的外观；
- 面板里的三段比例也能用它着色，不必为了颜色整体上 WebView。

## B｜不改组件，用 `Badge` 代替

footer 变成 `[峰价] 2h 14m 后切换`，前面是一个小胶囊而不是彩色文字。

- 零改动；
- 但胶囊比文字重，footer 只有两行，视觉上会更"吵"；
- 面板里的比例仍做不到着色（那段是长数字串，套三个胶囊更怪）。

## 我的建议

A。它把"颜色"变成 GenUI 的一个通用能力，而不是为某个插件特批；而且语义色已经存在，
新增的只是把 `tone` 接到 `Text` 上的一行映射与一个测试。
