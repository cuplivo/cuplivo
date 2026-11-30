-- cpl-new-words: 选中一个词就存下来，按 1/3/7/21 天回来复习。
--
-- 落点是 `selection.actions`：用户选中文字后，快捷工具条上出现「生词本」，
-- 点它宿主就把选中的文字作为 `config.inputs.text` 传进来。同一个
-- `panel_state` 也负责面板本身，靠 `config.slot` 分辨。
--
-- 沙箱没有 os/io：时间来自 `cuplivo.clock()`，存储走 `cuplivo.store`。
-- 节点是普通表，`cuplivo.genui` 只在最外层序列化一次。

local STORE = 'words.json'
-- 间隔按「复习过几次」排：0 次（刚存下）现在就要复习，之后 1、3、7、21 天。
local GAPS = { 0, 1, 3, 7, 21 }

local function nextGap(reviews)
  return GAPS[reviews + 1]
end

local function loadAll()
  local raw = cuplivo.store('get', STORE)
  if type(raw) ~= 'table' then return {} end
  local out = {}
  for _, record in ipairs(raw) do
    if type(record) == 'table' and type(record.text) == 'string' then
      out[#out + 1] = record
    end
  end
  return out
end

--- 同一句里重复选同一个词，只算一次：用户要的是「记住这个词」，不是计数。
local function findWord(records, text)
  for index, record in ipairs(records) do
    if record.text == text then return index, record end
  end
  return nil, nil
end

local function daysBetween(fromIso, toIso)
  if type(fromIso) ~= 'string' or type(toIso) ~= 'string' then return nil end
  local y1, m1, d1 = fromIso:match('^(%d+)-(%d+)-(%d+)$')
  local y2, m2, d2 = toIso:match('^(%d+)-(%d+)-(%d+)$')
  if not y1 or not y2 then return nil end
  -- 只比较日期：同一天内再选一次不算跨天。
  return (y2 - y1) * 365 + (m2 - m1) * 30 + (d2 - d1)
end

local function dueList(records, today)
  local due, later = {}, {}
  for _, record in ipairs(records) do
    local reviews = tonumber(record.reviews) or 0
    local gap = nextGap(reviews)
    if gap == nil then
      later[#later + 1] = { record = record, label = '已掌握' }
    else
      local elapsed = daysBetween(record.lastAt or record.at, today)
      if elapsed == nil or elapsed >= gap then
        due[#due + 1] = record
      else
        later[#later + 1] = { record = record, label = (gap - elapsed) .. ' 天后' }
      end
    end
  end
  return due, later
end

--- 选中文字里取第一个像词的片段：英文按词切，其他按整段（最多 12 字）。
local function pickWord(text)
  text = text or ''
  local trimmed = text:gsub('^%s+', ''):gsub('%s+$', '')
  if trimmed == '' then return nil end
  local word = trimmed:match("^[%a][%a%-']*")
  if word then return word end
  if #trimmed > 12 then return trimmed:sub(1, 12) end
  return trimmed
end

--- 词所在的那一句，太长就截断——句子的用处是提醒语境，不是全文。
local function sentenceAround(text, word)
  text = text or ''
  local at = text:find(word, 1, true)
  if not at then return text end
  local before = text:sub(1, at - 1)
  local after = text:sub(at + #word)
  local left = before:match('([^%.%!%?。！？]*)$') or before
  local right = after:match('^([^%.%!%?。！？]*)') or after
  local sentence = (left .. word .. right):gsub('^%s+', ''):gsub('%s+$', '')
  if #sentence > 160 then sentence = sentence:sub(1, 160) end
  return sentence
end

--- 返回：词、错误、复习次数。
local function remember(text, today)
  local word = pickWord(text)
  if word == nil then return nil, '没有可保存的文字' end
  local records = loadAll()
  local index, existing = findWord(records, word)
  if existing ~= nil then
    -- 再选一次 = 复习了一次：推进间隔，并把句子换成这次看到的。
    local reviews = (tonumber(existing.reviews) or 0) + 1
    records[index].reviews = reviews
    records[index].lastAt = today
    records[index].sentence = sentenceAround(text, word)
    -- 同步合并按这条时间裁决同一词的两次复习，谁新听谁的。
    records[index].updatedAt = cuplivo.clock().epochMs
    cuplivo.store('set', STORE, records)
    return word, nil, reviews
  end
  records[#records + 1] = {
    text = word,
    sentence = sentenceAround(text, word),
    at = today,
    lastAt = today,
    reviews = 0,
    -- 合并的时钟：同一条记录在另一台设备上被改过时，这个数大的那份留下。
    updatedAt = cuplivo.clock().epochMs,
  }
  cuplivo.store('set', STORE, records)
  return word, nil, 0
end

--- 一次生成：把词拆成「中文·英文释义」和「词源助记」两行。
--- 没有模型（或没声明 llm 能力）时返回 nil，卡片就只显示它真知道的东西。
local function defineWithModel(word, sentence)
  if type(cuplivo.llm) ~= 'function' then return nil end
  local prompt = table.concat({
    'Explain the English word "' .. word .. '" for a Chinese learner.',
    'Context sentence: ' .. (sentence or ''),
    'Reply with exactly three lines and nothing else:',
    '1) the word',
    '2) 中文释义 | English definition (one short line each)',
    '3) 词源助记: one sentence on the origin or a memory hook',
  }, '\n')
  local ok, answer = pcall(cuplivo.llm, prompt, 'define')
  if not ok or type(answer) ~= 'string' then return nil end
  local lines = {}
  for line in answer:gmatch('[^\r\n]+') do
    line = line:gsub('^%s*%d+%)%s*', ''):gsub('^%s+', ''):gsub('%s+$', '')
    if line ~= '' and #lines < 3 then lines[#lines + 1] = line end
  end
  if #lines < 2 then return nil end
  return { meaning = lines[2], origin = lines[3] }
end

local function confirmSurface(word, reviews, hint)
  local gap = nextGap(reviews or 0)
  local when
  if gap == 0 then
    when = '现在就可以复习'
  elseif gap then
    when = gap .. ' 天后再见'
  else
    when = '已掌握'
  end
  local children = {
    { type = 'Text', text = word, variant = 'title' },
  }
  if hint and hint.meaning then
    children[#children + 1] = { type = 'Text', text = hint.meaning, variant = 'body' }
  end
  if hint and hint.origin then
    children[#children + 1] = {
      type = 'Text',
      text = hint.origin,
      variant = 'caption',
      tone = 'neutral',
    }
  end
  children[#children + 1] = {
    type = 'Text',
    text = '已记下 · ' .. when,
    variant = 'caption',
    tone = 'success',
  }
  return { type = 'Column', gap = 'small', children = children }
end

local function panelSurface(today)
  local records = loadAll()
  if #records == 0 then
    return {
      type = 'Text',
      text = '还没有生词。选中一个词，点工具条上的「生词本」。',
      variant = 'caption',
      tone = 'neutral',
    }
  end
  local due, later = dueList(records, today)
  local children = {
    {
      type = 'Text',
      text = string.format('今天要复习 · %d', #due),
      variant = 'caption',
      tone = #due > 0 and 'warning' or 'neutral',
    },
  }
  if #due == 0 then
    children[#children + 1] = {
      type = 'Text',
      text = '都复习过了。',
      variant = 'caption',
      tone = 'success',
    }
  end
  for _, record in ipairs(due) do
    children[#children + 1] = {
      type = 'Column',
      gap = 'none',
      children = {
        { type = 'Text', text = record.text, variant = 'body' },
        {
          type = 'Text',
          text = record.sentence or '',
          variant = 'caption',
          tone = 'neutral',
        },
      },
    }
  end
  if #later > 0 then
    children[#children + 1] = {
      type = 'Text',
      text = string.format('之后 · %d', #later),
      variant = 'caption',
      tone = 'neutral',
    }
    for _, entry in ipairs(later) do
      children[#children + 1] = {
        type = 'Row',
        gap = 'small',
        children = {
          { type = 'Text', text = entry.record.text, variant = 'body' },
          {
            type = 'Text',
            text = entry.label,
            variant = 'caption',
            tone = 'neutral',
          },
        },
      }
    end
  end
  return { type = 'Column', gap = 'small', children = children }
end

function panel_state(config)
  local clock = cuplivo.clock()
  local today = clock.localDate or ''
  local slot = type(config) == 'table' and config.slot or nil
  local inputs = type(config) == 'table' and config.inputs or {}

  if slot == 'selection.actions' then
    local word, err, reviews = remember(inputs.text, today)
    if word == nil then
      return cuplivo.genui({
        type = 'Text',
        text = err or '没有可保存的文字',
        variant = 'caption',
        tone = 'warning',
      })
    end
    local sentence = inputs.text or ''
    return cuplivo.genui(confirmSurface(word, reviews, defineWithModel(word, sentence)))
  end

  return cuplivo.genui(panelSurface(today))
end
