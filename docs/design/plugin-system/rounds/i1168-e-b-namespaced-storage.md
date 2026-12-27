# #1168 · E-B — 给每个插件一段带前缀的 localStorage

## 新情况

真实来源（`http://127.0.0.1:<端口>`）让插件页面第一次有了浏览器存储，但**所有插件共享同一个来源**，
所以 `localStorage` 是同一个库：A 的键 B 能读、能覆盖（`e9c3cb13d` 的 reviewer 提示项）。

## 提议

不要关掉，而是**按插件隔离**：在 shim 里用一个 `Storage` 包装替换 `window.localStorage`，
所有键自动加上 `<pluginId>:` 前缀，只有声明了 `storage` 能力的插件才拿得到真的；
没声明的插件拿到的是一个抛错的对象。

```
const real = window.localStorage;
const prefix = pluginId + ':';
window.localStorage = granted
  ? { getItem: k => real.getItem(prefix + k), setItem: (k,v) => real.setItem(prefix+k,v),
      removeItem: k => real.removeItem(prefix+k),
      key: i => …, length: …, clear: () => /* 只清自己的前缀 */ }
  : new Proxy({}, {get(){ throw new Error('storage capability not granted'); }});
```

- 好处：插件作者熟悉 API；不需要教新的 `cuplivo.store`；工作区应用（浏览器面板）已经在用浏览器存储，
  语义一致。
- 代价（这是我不推荐它的原因）：
  1. **`length`/`key`/`clear` 必须在前缀空间里重写**，只写 getItem/setItem 会让 `clear()` 清掉别人的键 ——
     一个漏掉的方法就是跨插件破坏。
  2. **没有上限**：`localStorage` 是每来源 5 MB，所有插件共享这一个额度，A 可以把 B 挤爆；
     现在的 `cuplivo.store` 是按插件目录、有大小管的。
  3. **两套存储 API 做同一件事**：`cuplivo.store`（`<plugin>/data/`、同步、备份）与 `localStorage`
     （浏览器的、不同步、不备份）。插件作者会选错，而选错的一方在换设备后数据消失。
  4. **卸载不清理**：插件文件夹删了，前缀键还留在 origin 里，没有归属可查可清。
  5. 与 `plugin_web_bridge.dart:20` 的「故意没有存储」这句话相反，得改文档、改能力卡文案。

## 测试

- 前缀隔离：两个插件写同名键互不影响；`clear()` 只清自己。
- 未授予 `storage` 的插件访问即抛错，且页面其余功能正常。
- 额度共享的行为（A 写满后 B 写失败）写明，不假装有隔离上限。
