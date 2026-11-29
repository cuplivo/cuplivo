function panel_state()
  local calls = cuplivo.store('get', 'calls.json')
  local n = tonumber(calls) or 0
  n = n + 1
  cuplivo.store('set', 'calls.json', tostring(n))

  return cuplivo.genui({
    type = 'Row',
    gap = 'small',
    distribution = 'fit',
    children = {
      { type = 'Text', text = '你好，我是插件' },
      { type = 'Badge', text = '第 ' .. n .. ' 次', tone = 'neutral' },
    },
  })
end
