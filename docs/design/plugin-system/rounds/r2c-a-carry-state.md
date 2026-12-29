# 方案 A｜宿主替插件保住状态与焦点

> 轮 R2c。**「重渲染不丢焦点」有可能，但要动 GenUI 一处。**
> 先把两个查实的事实摆出来，因为它们决定了这不是可选项。

读代码得到（`ui_surface_controller.dart:142-175`、`ui_surface_state.dart:33-57`、
`genui_node.dart:150,192`）：

1. 源一变就 `_epoch++`，而节点 key 是 `ValueKey((controller, id, epoch))` → 元素重建 → 焦点必丢。
2. 源一变就 `_state = UiSurfaceState.normalize(parsed.program)`，**没把旧输入值传进去** → 输入值回到默认。

第 2 条是真 bug，不是体验瑕疵：页脚放一个开关，宿主每 60 秒 invalidate 一次，
用户刚拨的开关就会**每分钟弹回去一次**。

## 用户会看到什么

- 页脚里的开关拨了就是拨了，下一次刷新不会弹回。
- 面板里表单填到一半，插件因为别的原因重渲染，**文字还在、光标还在原位**。

## 实际要落的东西

1. **状态回填（宿主侧，不动 GenUI）**：
   `updateSource` 前取 `controller.state.inputs`，之后用
   `controller.setInputs(旧值, token: controller.token)` 回填；
   新文档里已经删掉的输入忽略（`setInputs` 会拒，捕获即可）。
2. **焦点恢复（GenUI 加一个公开方法）**：
   `GenUiInteractions` 内部已有按 id 的焦点注册表（`registerFocus`），
   加一个 `bool requestFocus(String id)`（约 10 行），宿主记住"重渲染前哪个输入有焦点"，
   重渲染后按 id 请求一次。
3. **稳定 id 是前提**：前置库给节点分配名字时，交互节点优先用作者写的 `id`
   （没有则用路径派生），保证同一次插件版本里 id 稳定。

## 代价

- 动共享层一处（`genui_interactions.dart` 加方法）。加法，不改消息侧行为。
- `setInputs` 回填是一次额外通知，槽位会多画一帧——可接受，但要测。
- 输入法正在组合（拼音未上屏）时重渲染，恢复焦点要**同时恢复选区**，否则光标跳到开头。
  这条要一个真实的 widget 测试，不能只靠肉眼。
- 插件若刻意改了交互节点的结构（换 id、换组件），焦点仍会丢——那是它自己的选择，
  宿主不该猜。

## 适合

页脚、面板里会出现可交互控件（开关、下拉、滑块），且用户会在刷新间隙操作它们。

## 不做

- 不在每次按键时回调 Lua（`onChange` 是另一件事，见 `follow-ups.md` §2）。
- 不恢复非输入控件（按钮、图表）的焦点——它们没有持久焦点概念。
