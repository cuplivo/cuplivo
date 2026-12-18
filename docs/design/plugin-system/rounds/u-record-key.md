# `recordKey` 声明了但合并器不读

## 现状

清单可以写：

```json
"sync": {
  "merge": [
    { "path": "data/words.json", "mode": "union",
      "recordKey": ["text"] }
  ]
}
```

`recordKey` 存进了 `PluginMergeRule`，测试断言"union 必须带 recordKey"，**然后没有
任何代码读它**。合并器（`plugin_data_merge.dart`）实际做的是：

```
按整条记录的规范 JSON 去重 → 排序 → 输出
```

于是两端各存同一条记录、字段不一样时：

| 设备 A | 设备 B | 合并结果 |
|---|---|---|
| `{"text":"serendipity","reviews":1}` | `{"text":"serendipity","reviews":2}` | **两条** |

生词本正好会这样：你在 A 存了一次词、复习过一次，B 上存过一次但没复习。

## 两条路

### A｜真的按 `recordKey` 合并

同 key 视为同一条记录，冲突时按**记录内的时间字段**决胜（和业务行、workspace
文件同一套规矩：新的赢，相同则设备 id 大的赢）。

需要清单再声明一个时间字段：

```json
{ "path": "data/words.json", "mode": "union",
  "recordKey": ["text"], "recordClock": "updatedAt" }
```

- 插件每条记录写 `"updatedAt": "2026-11-30T12:00:00Z"`（或 epoch 秒）。
- 缺字段的记录 → 按 `recordKey` 合并但**取规范形式较大者**，这是确定性的，虽然
  没有意义；或者干脆拒绝该文件并上报。
- 代价：清单多一个字段、插件多一个义务、合并器多一段每记录比较。

### B｜删掉 `recordKey`，把不可变性写进规矩

union 的定义收窄为"**记录不可变，id 唯一**"：

- 一条记录一旦写入就不再改写；要记"复习了一次"，就追加一条
  `{"text":"serendipity","reviewedAt":"..."}` 或写另一个文件（计数器）。
- `recordKey` 从清单里删除（声明了却没人用，比不声明更坏：它让人以为有合并语义）。
- 代价：插件作者必须懂"append-only"，生词本要把 `reviews` 从记录里挪出去。

## 我的建议

**B**。理由：union 的价值就是"两台设备的追加日志并起来，谁也不丢"；一旦允许原地
改写记录，就必须有一条时间线来裁决，而那正是业务行已经做过的事——在插件数据里重做
一遍，等于把 LWW 的复杂度引到最不该有的地方。追加式记账还能让"复习"这件事天然带上
历史，而不是一个被覆盖的计数器。
