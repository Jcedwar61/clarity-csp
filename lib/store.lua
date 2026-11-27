--[[
  Clarity: small persistent key/value store.

  Why not ac.storage: Clarity's crash guard and updater must survive the script being
  killed or reloaded at any moment, and CSP reloads a PP filter whenever any file in its
  folder (or its settings folder) changes. So state is written immediately, as a tiny INI,
  to a folder CSP does not watch:

    Documents/Assetto Corsa/cfg/extension/state/clarity/<name>.ini

  Never write inside the filter folder or state/lua/pp_filters: that would trigger a reload.
]]

local store = {}

local root

function store.root()
  if root then return root end
  local base
  if type(ac.getFolder) == 'function' and ac.FolderID and ac.FolderID.ExtCfgUser then
    local ok, v = pcall(ac.getFolder, ac.FolderID.ExtCfgUser)
    if ok and type(v) == 'string' then base = v end
  end
  if not base then return nil end
  root = base:gsub('\\', '/') .. '/state/clarity'
  if type(io.createDir) == 'function' then pcall(io.createDir, root) end
  return root
end

local function serialize(values, order)
  local lines = {}
  for _, k in ipairs(order) do
    local v = values[k]
    if type(v) == 'boolean' then v = v and '1' or '0' end
    lines[#lines + 1] = k .. '=' .. tostring(v):gsub('[\r\n]', ' ')
  end
  return table.concat(lines, '\n') .. '\n'
end

local function parse(text, defaults)
  local r = {}
  for k, v in pairs(defaults) do r[k] = v end
  for line in string.gmatch(text or '', '[^\n]+') do
    local k, v = line:match('^%s*([%w_%.]+)%s*=(.*)$')
    if k and defaults[k] ~= nil then
      v = v:gsub('\r$', '')
      local t = type(defaults[k])
      if t == 'number' then r[k] = tonumber(v) or defaults[k]
      elseif t == 'boolean' then r[k] = v == '1' or v == 'true'
      else r[k] = v end
    end
  end
  return r
end

---Opens a store. Returns a table: read fields normally, assigning a field saves to disk at once.
---@param name string
---@param defaults table<string, string|number|boolean>
function store.open(name, defaults)
  local order = {}
  for k in pairs(defaults) do order[#order + 1] = k end
  table.sort(order)

  local dir = store.root()
  local path = dir and (dir .. '/' .. name .. '.ini')
  local canIO = path and type(io.load) == 'function' and type(io.save) == 'function'

  local values = parse(canIO and io.load(path, '') or '', defaults)
  local proxy = {}
  setmetatable(proxy, {
    __index = values,
    __newindex = function (_, k, v)
      if values[k] == v then return end
      values[k] = v
      if canIO then pcall(io.save, path, serialize(values, order)) end
    end,
  })
  return proxy, canIO
end

return store
