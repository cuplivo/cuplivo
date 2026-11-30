-- bootstrap.lua -- the Lua-side half of variant D's ABI.
-- Compiled into the wasm module as a C byte array (see gen_embed.py) and run
-- once per lua_State, before any plugin script. Keeps bridge.c tiny: JSON,
-- sandboxing and dispatch all live here.
--
-- Request  : {"op":"panel_state"|"call_tool","name":..,"script":..,"config":{},"args":{}}
-- Response : {"ok":true,"result":..} | {"ok":false,"error":".."}

local host_call = __cuplivo_host_call

--------------------------------------------------------------------------
-- JSON (encode + decode). Small, strict enough for plugin payloads.
--------------------------------------------------------------------------
local json = {}

local escapes = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b',
                  ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

local function esc(s)
  return (s:gsub('[%z\1-\31\\"]', function(c)
    local e = escapes[c]
    if e then return e end
    return string.format('\\u%04x', c:byte())
  end))
end

local function is_array(t)
  local n = 0
  for k in pairs(t) do
    if type(k) ~= 'number' then return false end
    n = n + 1
  end
  if n == 0 then return false end
  for i = 1, n do if t[i] == nil then return false end end
  return true
end

function json.encode(v)
  local ty = type(v)
  if v == nil then return 'null'
  elseif ty == 'boolean' then return v and 'true' or 'false'
  elseif ty == 'number' then
    if v ~= v or v == math.huge or v == -math.huge then return 'null' end
    if math.type(v) == 'integer' then return string.format('%d', v) end
    return string.format('%.17g', v)
  elseif ty == 'string' then return '"' .. esc(v) .. '"'
  elseif ty == 'table' then
    local out = {}
    if is_array(v) then
      for i = 1, #v do out[i] = json.encode(v[i]) end
      return '[' .. table.concat(out, ',') .. ']'
    end
    for k, val in pairs(v) do
      if type(k) == 'string' or type(k) == 'number' then
        out[#out + 1] = json.encode(tostring(k)) .. ':' .. json.encode(val)
      end
    end
    return '{' .. table.concat(out, ',') .. '}'
  end
  return '"<' .. ty .. '>"'
end

local Decoder = {}
Decoder.__index = Decoder

local function decode_error(str, pos, msg)
  error(string.format('json: %s at position %d', msg, pos), 0)
end

local function skip_ws(str, pos)
  local _, e = str:find('^[ \t\r\n]*', pos)
  return e + 1
end

local function utf8_char(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
  end
  if cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 0x1000),
                       0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
  end
  return string.char(0xF0 + math.floor(cp / 0x40000),
                     0x80 + math.floor(cp / 0x1000) % 0x40,
                     0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local parse_value

local function parse_string(str, pos)
  local buf, i = {}, pos + 1
  while true do
    local c = str:sub(i, i)
    if c == '' then decode_error(str, i, 'unterminated string') end
    if c == '"' then return table.concat(buf), i + 1 end
    if c == '\\' then
      local n = str:sub(i + 1, i + 1)
      if n == 'u' then
        local hex = str:sub(i + 2, i + 5)
        if not hex:match('^%x%x%x%x$') then decode_error(str, i, 'bad \\u escape') end
        local cp = tonumber(hex, 16)
        i = i + 6
        if cp >= 0xD800 and cp <= 0xDBFF then
          local lo = str:sub(i, i + 5)
          local lcp = tonumber(lo:match('^\\u(%x%x%x%x)$') or '', 16)
          if lcp and lcp >= 0xDC00 and lcp <= 0xDFFF then
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (lcp - 0xDC00)
            i = i + 6
          end
        end
        buf[#buf + 1] = utf8_char(cp)
      else
        local map = { b = '\b', f = '\f', n = '\n', r = '\r', t = '\t',
                      ['"'] = '"', ['\\'] = '\\', ['/'] = '/' }
        local ch = map[n]
        if not ch then decode_error(str, i, 'bad escape \\' .. n) end
        buf[#buf + 1] = ch
        i = i + 2
      end
    else
      local _, e = str:find('^[^"\\]+', i)
      if e then
        buf[#buf + 1] = str:sub(i, e)
        i = e + 1
      else
        buf[#buf + 1] = c
        i = i + 1
      end
    end
  end
end

local function parse_number(str, pos)
  local s, e = str:find('^-?%d+%.?%d*[eE]?[-+]?%d*', pos)
  if not s then decode_error(str, pos, 'bad number') end
  local txt = str:sub(s, e)
  local n = tonumber(txt)
  if n == nil then decode_error(str, pos, 'bad number') end
  return n, e + 1
end

local function parse_array(str, pos)
  local out, i = {}, skip_ws(str, pos + 1)
  if str:sub(i, i) == ']' then return out, i + 1 end
  while true do
    local v
    v, i = parse_value(str, i)
    out[#out + 1] = v
    i = skip_ws(str, i)
    local c = str:sub(i, i)
    if c == ',' then i = skip_ws(str, i + 1)
    elseif c == ']' then return out, i + 1
    else decode_error(str, i, "expected ',' or ']'") end
  end
end

local function parse_object(str, pos)
  local out, i = {}, skip_ws(str, pos + 1)
  if str:sub(i, i) == '}' then return out, i + 1 end
  while true do
    if str:sub(i, i) ~= '"' then decode_error(str, i, 'expected key') end
    local k
    k, i = parse_string(str, i)
    i = skip_ws(str, i)
    if str:sub(i, i) ~= ':' then decode_error(str, i, "expected ':'") end
    i = skip_ws(str, i + 1)
    local v
    v, i = parse_value(str, i)
    out[k] = v
    i = skip_ws(str, i)
    local c = str:sub(i, i)
    if c == ',' then i = skip_ws(str, i + 1)
    elseif c == '}' then return out, i + 1
    else decode_error(str, i, "expected ',' or '}'") end
  end
end

parse_value = function(str, pos)
  local c = str:sub(pos, pos)
  if c == '{' then return parse_object(str, pos)
  elseif c == '[' then return parse_array(str, pos)
  elseif c == '"' then return parse_string(str, pos)
  elseif c == 't' then
    if str:sub(pos, pos + 3) ~= 'true' then decode_error(str, pos, 'bad literal') end
    return true, pos + 4
  elseif c == 'f' then
    if str:sub(pos, pos + 4) ~= 'false' then decode_error(str, pos, 'bad literal') end
    return false, pos + 5
  elseif c == 'n' then
    if str:sub(pos, pos + 3) ~= 'null' then decode_error(str, pos, 'bad literal') end
    return nil, pos + 4
  end
  return parse_number(str, pos)
end

function json.decode(str)
  local pos = skip_ws(str, 1)
  local v, after = parse_value(str, pos)
  after = skip_ws(str, after)
  if after <= #str then decode_error(str, after, 'trailing data') end
  return v
end

--------------------------------------------------------------------------
-- host bridge: every side effect is an RPC through cuplivo.host_call
--------------------------------------------------------------------------
local function rpc(kind, payload)
  local req = json.encode({ kind = kind, payload = payload })
  local raw = host_call(req)
  local resp = json.decode(raw)
  if type(resp) ~= 'table' then error('host returned a non-object', 0) end
  if resp.ok == false then error(resp.error or ('host rejected ' .. kind), 0) end
  return resp.result
end

local function make_cuplivo(plugin_id)
  local api = {}
  function api.log(level, message, fields)
    return rpc('log', { level = level, message = tostring(message), fields = fields })
  end
  function api.http(request)
    return rpc('http', request)
  end
  function api.store(op, key, value)
    return rpc('store', { op = op, key = key, value = value })
  end
  local ui = {}
  function ui.footer(tree)
    return rpc('ui.footer', { tree = tree })
  end
  setmetatable(ui, { __call = function(_, action, payload)
    return rpc('ui', { action = action, payload = payload })
  end })
  api.ui = ui
  api.providers = {
    list = function() return rpc('providers.list', {}) end,
    balance = function(id) return rpc('providers.balance', { id = id }) end,
  }
  api.usage = {
    summary = function(opts) return rpc('usage.summary', opts or {}) end,
  }
  -- One prompt in, one answer out, on the model the user configured. The gate
  -- refuses unless the manifest declares the `llm` capability, and a build with
  -- no model wired answers 'no model is configured' instead of an empty string.
  function api.llm(prompt, role)
    return rpc('llm.generate', {
      prompt = tostring(prompt or ''),
      role = role == nil and '' or tostring(role),
    })
  end
  api.clock = function() return rpc('clock', {}) end
  api.id = plugin_id
  function api.genui(tree) return __cpl_genui(tree) end

  return api
end

--------------------------------------------------------------------------
-- dispatch
--------------------------------------------------------------------------
local function sandbox(cuplivo)
  local env = {}
  env.cuplivo = cuplivo
  -- a deliberately small prelude: no io/os/package/debug, no dofile/loadfile
  for _, name in ipairs({ 'assert', 'error', 'ipairs', 'next', 'pairs', 'pcall',
                          'select', 'tonumber', 'tostring', 'type', 'xpcall',
                          'string', 'table', 'math', 'utf8', 'coroutine' }) do
    env[name] = _G[name]
  end
  env._VERSION = _VERSION
  return env
end

-- Round R2d variant 乙 probe: a persistent env, loaded once by `op = 'load'`.
local g_loaded_env = nil

function __cuplivo_dispatch(request_json)
  local ok, response = pcall(function()
    local req = json.decode(request_json)
    if type(req) ~= 'table' then error('request must be a JSON object', 0) end
    local op = req.op or 'panel_state'
    local env

    if op == 'load' then
      local script = req.script
      if type(script) ~= 'string' or script == '' then error('request.script is required', 0) end
      g_loaded_env = nil
      env = sandbox(make_cuplivo(req.plugin_id or 'local'))
      env.config = req.config or {}
      local chunk, load_err = load(script, '=plugin', 't', env)
      if not chunk then error('syntax: ' .. tostring(load_err), 0) end
      local run_ok, run_err = pcall(chunk)
      if not run_ok then error('load: ' .. tostring(run_err), 0) end
      g_loaded_env = env
      return { loaded = true }
    elseif g_loaded_env then
      env = g_loaded_env
      env.config = req.config or {}
    else
      local script = req.script
      if type(script) ~= 'string' or script == '' then error('request.script is required', 0) end
      env = sandbox(make_cuplivo(req.plugin_id or 'local'))
      env.config = req.config or {}
      local chunk, load_err = load(script, '=plugin', 't', env)
      if not chunk then error('syntax: ' .. tostring(load_err), 0) end
      local run_ok, run_err = pcall(chunk)
      if not run_ok then error('load: ' .. tostring(run_err), 0) end
    end

    local op = req.op or 'panel_state'
    if op == 'panel_state' then
      if type(env.panel_state) ~= 'function' then error('plugin defines no panel_state', 0) end
      return env.panel_state(env.config)
    elseif op == 'call_tool' then
      local name = req.name
      if type(name) ~= 'string' then error('call_tool needs a name', 0) end
      local fn = env['tool_' .. name]
      if type(fn) ~= 'function' then error('plugin defines no tool_' .. name, 0) end
      return fn(req.args or {}, env.config)
    elseif op == 'list_tools' then
      local names = {}
      for k in pairs(env) do
        if type(k) == 'string' and k:sub(1, 5) == 'tool_' and type(env[k]) == 'function' then
          names[#names + 1] = k:sub(6)
        end
      end
      table.sort(names)
      return names
    elseif op == 'on_tick' then
      if type(env.on_tick) ~= 'function' then return { skipped = true } end
      return env.on_tick(env.config)
    end
    error('unknown op: ' .. tostring(op), 0)
  end)

  if ok then
    local encoded_ok, encoded = pcall(json.encode, { ok = true, result = response })
    if encoded_ok then return encoded end
    return json.encode({ ok = false, error = 'result is not encodable: ' .. tostring(encoded) })
  end
  return json.encode({ ok = false, error = tostring(response) })
end

-- Serializer, compiled into the kernel (round R2d variant 甲).
local INTERACTIVE = {
  TextField = 'string', NumberField = 'number', Slider = 'number',
  Switch = 'boolean', Checkbox = 'boolean', Select = 'string',
  RadioGroup = 'string',
}
local KNOWN = {
  Column = true, Row = true, Section = true, Divider = true, Text = true,
  Markdown = true, Formula = true, Metric = true, Badge = true, Callout = true,
  TextField = true, NumberField = true, Slider = true, Switch = true,
  Checkbox = true, Select = true, RadioGroup = true, Form = true, Button = true,
  DataTable = true, Chart = true,
}
local DEFAULT = { boolean = 'false', number = '0', string = '""' }

local ESC = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b',
              ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

local function esc(s)
  return (tostring(s):gsub('[%z\1-\31\\"]', function(c)
    local e = ESC[c]
    if e then return e end
    return string.format('\\u%04x', c:byte())
  end))
end

-- Lua cannot tell an empty array from an empty object; these property names are
-- the array-valued ones in the catalog, so `{}` means `[]` for them.
local ARRAY_KEYS = { children = true, data = true, columns = true, options = true, x = true, y = true }

local function literal(v, key)
  local t = type(v)
  if v == nil then return 'null' end
  if t == 'boolean' then return v and 'true' or 'false' end
  if t == 'number' then
    if v ~= v or v == math.huge or v == -math.huge then return 'null' end
    if math.type(v) == 'integer' then return string.format('%d', v) end
    return string.format('%.14g', v)
  end
  if t == 'string' then return '"' .. esc(v) .. '"' end
  if t == 'table' then
    local n = #v
    if n > 0 then
      local out = {}
      for i = 1, n do out[i] = literal(v[i]) end
      return '[' .. table.concat(out, ',') .. ']'
    end
    local keys = {}
    if n == 0 and key and ARRAY_KEYS[key] then return '[]' end
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local out = {}
    for _, k in ipairs(keys) do
      out[#out + 1] = '"' .. esc(k) .. '":' .. literal(v[k], k)
    end
    return '{' .. table.concat(out, ',') .. '}'
  end
  return '"<' .. t .. '>"'
end

local MAX_NODES, MAX_DEPTH = 256, 16

local function serialize(tree)
  local nodes, states, seen = {}, {}, {}
  local count = 0
  local nextId = 0
  local function fail(msg) error('genui: ' .. msg, 0) end

  local function walk(node, depth, forceName)
    if type(node) ~= 'table' then fail('node must be a table, got ' .. type(node)) end
    if depth > MAX_DEPTH then fail('depth > ' .. MAX_DEPTH) end
    count = count + 1
    if count > MAX_NODES then fail('more than ' .. MAX_NODES .. ' nodes') end

    local kind = node.type
    if type(kind) ~= 'string' then fail('node.type is required') end
    if not KNOWN[kind] then
      -- Rule 1: an unknown component becomes one visible node; the rest survives.
      local original = kind
      kind = 'Callout'
      node = { type = 'Callout', text = '未知组件：' .. original, tone = 'error' }
    end

    local name
    local interactive = INTERACTIVE[kind]
    if forceName then
      -- `root` has to be a component declaration of its own; an alias is invalid.
      name = forceName
      if seen[name] then fail('duplicate node name ' .. name) end
      seen[name] = true
    elseif node.id ~= nil and type(node.id) == 'string' and node.id:match('^[%a_][%w_]*$') then
      name = 'n_' .. node.id
      if seen[name] then fail('duplicate id ' .. node.id) end
      seen[name] = true
      if interactive and not states[node.id] then
        local declared = node.value
        local text
        if interactive == 'boolean' then
          text = 'boolean = ' .. tostring(declared == true)
        elseif interactive == 'number' then
          text = 'number = ' .. literal(tonumber(declared) or 0)
        else
          text = 'string = ' .. (declared ~= nil and literal(tostring(declared)) or '""')
        end
        states[node.id] = text
      end
    else
      if interactive then fail(kind .. ' needs a stable id') end
      nextId = nextId + 1
      name = 'n' .. nextId
    end

    local children = node.children
    local childNames = {}
    if type(children) == 'table' then
      for _, child in ipairs(children) do
        childNames[#childNames + 1] = walk(child, depth + 1, nil)
      end
    end

    local props = {}
    if #childNames > 0 then props[#props + 1] = 'children=[' .. table.concat(childNames, ',') .. ']' end
    if interactive then props[#props + 1] = 'bind=$' .. node.id end

    local action = node.action
    if type(action) == 'table' then
      props[#props + 1] = 'action=Ask(text=' .. literal(tostring(action.id or 'action')) ..
        ', context=' .. literal(action.payload or {}) .. ')'
    end

    local skip = { type = true, id = true, children = true, action = true }
    if interactive then skip.value = true end
    local keys = {}
    for k in pairs(node) do if not skip[k] then keys[#keys + 1] = k end end
    table.sort(keys)
    for _, k in ipairs(keys) do
      props[#props + 1] = k .. '=' .. literal(node[k], k)
    end

    nodes[#nodes + 1] = name .. ' = ' .. kind .. '(' .. table.concat(props, ', ') .. ')'
    return name
  end

  local root
  local ok, err = pcall(function() root = walk(tree, 0, 'root') end)
  if not ok then
    -- Rule 1's sibling: a tree that cannot be built becomes one visible error,
    -- never a half-built document.
    nodes = { 'root = Callout(text=' .. literal(tostring(err)) .. ', tone="error")' }
    states = {}
    root = 'root'
  end

  local out = { 'ui 1 catalog "kelivo.native/1"' }
  local stateNames = {}
  for k in pairs(states) do stateNames[#stateNames + 1] = k end
  table.sort(stateNames)
  for _, k in ipairs(stateNames) do
    out[#out + 1] = '$' .. k .. ': ' .. states[k]
  end
  -- `root` is declared as a component by walk(forceName='root'); no alias line.
  for _, line in ipairs(nodes) do
    out[#out + 1] = line
  end
  local doc = table.concat(out, '\n') .. '\n'
  if #doc > 256 * 1024 then fail('source > 256 KiB') end
  return doc
end

-- The plugin namespace is already in the sandbox env when this chunk runs,
-- so the prelude hangs the serializer on it: `return cuplivo.genui{...}`.
function __cpl_genui(tree) return serialize(tree) end
