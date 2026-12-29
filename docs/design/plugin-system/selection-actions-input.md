# `selection.actions`：页面收到的输入

插件作者只需要看这一份；界面文案的语言由 ARB 负责，不要在这里维护多份翻译。

选择动作渲染 `selection.actions` 时，`config.inputs` 是：

```json
{"text": "选中的文字", "action": "清单里的 action id", "slot": "selection.actions"}
```

- `text`：用户选中的文字。
- `action`：用户点击的动作 `id`。同一个插件的两个动作，除此之外没有区别；只传
  `text` 时，「查词」和「查词源」会得到同一个页面。
- `slot`：固定为 `"selection.actions"`。

宿主不会传插件名；页面要显示什么，由插件自己的标题和内容决定。
