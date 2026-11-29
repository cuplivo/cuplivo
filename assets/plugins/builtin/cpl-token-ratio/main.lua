-- cpl-token-ratio: 今日 token 用量 + 缓存比例 + 峰谷状态。
-- 数据来自宿主追加的账本（plugin_usage_ledger），消息删了账本仍在。
-- 沙箱没有 os/io，日历与北京时间都由 `cuplivo.clock()` 给出。

local PEAK_WINDOWS = { { 9 * 60, 12 * 60 }, { 14 * 60, 18 * 60 } }

local function fmtTokens(n)
  if n >= 1000000 then return string.format('%.1fM', n / 1000000) end
  if n >= 1000 then return string.format('%.0fK', n / 1000) end
  return tostring(math.floor(n))
end

-- 三位有效数字，和原插件口径一致
local function fmtPart(x)
  if x <= 0 then return '0.00' end
  local digits = math.max(0, 2 - math.floor(math.log(x, 10)))
  if digits > 4 then digits = 4 end
  local s = string.format('%.' .. digits .. 'f', x)
  if tonumber(s) == 0 then return '<0.0001' end
  return s
end

local function minutesOf(hour, minute)
  return hour * 60 + minute
end

-- 北京时间工作日 09:00-12:00、14:00-18:00 为峰；周末全天为谷
local function peakAt(weekday, minutes)
  if weekday == 6 or weekday == 7 then return false end
  for _, w in ipairs(PEAK_WINDOWS) do
    if minutes >= w[1] and minutes < w[2] then return true end
  end
  return false
end

-- 下一次状态切换还有多久（进到下一个工作日/窗口边界）
local function secondsToFlip(clock)
  local weekday = clock.beijingWeekday or 1
  local minutes = minutesOf(clock.beijingHour or 0, clock.beijingMinute or 0)
  local peak = peakAt(weekday, minutes)
  -- 以分钟为步长向前推，最多 8 天
  for step = 1, 8 * 24 * 60 do
    local m = minutes + step
    local d = ((weekday - 1) + math.floor(m / 1440)) % 7 + 1
    if peakAt(d, m % 1440) ~= peak then return step * 60 end
  end
  return nil
end

local function fmtCountdown(seconds)
  if not seconds then return '—' end
  local h = math.floor(seconds / 3600)
  local m = math.floor((seconds % 3600) / 60)
  if h >= 24 then return string.format('%dd %dh', math.floor(h / 24), h % 24) end
  if h > 0 then return string.format('%dh %dm', h, m) end
  return string.format('%dm', m)
end

-- 宿主每天都写一份汇总（几十字节），页脚只读它。
-- 直接读当天的明细在记录多了以后会撞内核 64 KiB 的回复缓冲。
local function todayTotals(clock)
  local day = clock.localDate or ''
  local summary = cuplivo.store('get', 'ledger/' .. day .. '.sum.json')
  if type(summary) == 'table' then
    return {
      input = tonumber(summary.input) or 0,
      output = tonumber(summary.output) or 0,
      cacheRead = tonumber(summary.cacheRead) or 0,
      total = tonumber(summary.total) or 0,
    }
  end
  return { input = 0, output = 0, cacheRead = 0, total = 0 }
end

function panel_state()
  local clock = cuplivo.clock()
  local totals = todayTotals(clock)

  local weekday = clock.beijingWeekday or 1
  local minutes = minutesOf(clock.beijingHour or 0, clock.beijingMinute or 0)
  local peak = peakAt(weekday, minutes)

  -- One line, nothing else (U-Footer): the sidebar is 232 px wide, and GenUI's
  -- Row lays children out in equal columns, so several Text nodes stack instead
  -- of sharing a line. A single Text wraps as prose and stays on one line.
  local state = peak and '峰价' or '谷价'
  local flip = fmtCountdown(secondsToFlip(clock))
  return cuplivo.genui({
    type = 'Text',
    text = string.format(
      '今日 %s tokens · %s · %s 后切换',
      fmtTokens(totals.total),
      state,
      flip
    ),
    variant = 'caption',
    tone = peak and 'warning' or 'success',
  })
end
