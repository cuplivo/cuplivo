# selection.actions: page inputs

The same field set, one section per UI locale the app ships.

## English

When a `selection.actions` page renders, `config.inputs` contains:

- `text`: the selected text.
- `action`: the `id` of the action the user tapped.
- `slot`: always `"selection.actions"`.

Two actions of one plugin are otherwise identical; read `action` to tell
"look up" from "word origin". The host does not send the plugin name.

## 简体中文（zh / zh_Hans）

`selection.actions` 页面渲染时，`config.inputs` 是：

- `text`：选中的文字。
- `action`：用户点击的动作 `id`。
- `slot`：固定为 `"selection.actions"`。

同一个插件的两个动作，除此之外没有区别；请读 `action` 区分「查词」与
「查词源」。宿主不会传插件名。

## 繁體中文（zh_Hant）

`selection.actions` 頁面渲染時，`config.inputs` 是：

- `text`：選取的文字。
- `action`：使用者點擊的動作 `id`。
- `slot`：固定為 `"selection.actions"`。

同一個外掛的兩個動作，除此之外沒有區別；請讀 `action` 區分「查詞」與
「查詞源」。宿主不會傳外掛名稱。

## 한국어 (ko)

`selection.actions` 페이지가 렌더링될 때 `config.inputs`에는 다음이 들어 있습니다:

- `text`: 선택한 텍스트.
- `action`: 사용자가 누른 액션의 `id`.
- `slot`: 항상 `"selection.actions"`.

한 플러그인의 두 액션은 이 필드가 없으면 구분되지 않습니다. `action`으로
"단어 찾기"와 "어원 보기"를 구분하세요. 호스트는 플러그인 이름을 보내지 않습니다.

## Русский (ru)

При рендере страницы `selection.actions` в `config.inputs` приходят:

- `text`: выделенный текст.
- `action`: `id` действия, которое выбрал пользователь.
- `slot`: всегда `"selection.actions"`.

Иначе два действия одного плагина неразличимы; читайте `action`, чтобы отличить
«поиск слова» от «происхождение слова». Имя плагина хост не передаёт.

## Türkçe (tr)

`selection.actions` sayfası çizilirken `config.inputs` şunları taşır:

- `text`: seçilen metin.
- `action`: kullanıcının dokunduğu eylemin `id` değeri.
- `slot`: her zaman `"selection.actions"`.

Aksi hâlde bir eklentinin iki eylemi ayırt edilemez; "sözcüğü ara" ile
"kökenini göster" arasındaki farkı `action` üzerinden okuyun. Ana makine eklenti
adını göndermez.

## 中文（zh_Hans 与 zh 共用）

本节的简体中文文案同时适用于 `zh` 与 `zh_Hans`；两者没有不同的字段语义。
