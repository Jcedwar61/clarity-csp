-- Stand-ins for the CSP Lua API, enough to run Clarity's code outside the game.
-- Files live in memory; nothing here writes to disk.
local M = { now = 1000000, remote = {}, queue = {}, calls = {} }

local function norm(p) return (tostring(p):gsub('\\', '/')) end

function M.install(host, keepFs)
  local fs, logs = keepFs or {}, {}
  M.fs, M.logs, M.remote, M.queue, M.failSave, M.now = fs, logs, {}, {}, nil, 1000000
  os.time = function () return M.now end
  M.clock = 0
  os.clock = function () return M.clock end

  local function read(p)
    if fs[p] ~= nil then return fs[p] end
    return host.read(p)
  end
  io.load = function (p, fallback)
    local d = read(norm(p))
    if d == nil then return fallback end
    return d
  end
  io.save = function (p, d)
    p = norm(p)
    -- M.failSave = path: the next save to it fails, once.
    if M.failSave and p:find(M.failSave, 1, true) then M.failSave = nil return false end
    fs[p] = d or ''
    return true
  end
  io.fileExists = function (p) return read(norm(p)) ~= nil end
  io.dirExists = function (d)
    d = norm(d) .. '/'
    for k in pairs(fs) do if k:sub(1, #d) == d then return true end end
    return false
  end
  io.createDir = function () return true end
  io.createFileDir = function () return true end
  io.move = function (a, b) fs[norm(b)], fs[norm(a)] = fs[norm(a)], nil return true end
  io.deleteFile = function (p) fs[norm(p)] = nil return true end
  io.scanDir = function (d, _, cb)
    d = norm(d) .. '/'
    local seen, names = {}, {}
    for k in pairs(fs) do
      if k:sub(1, #d) == d then
        local name, more = k:sub(#d + 1):match('^([^/]+)(/?)')
        if not seen[name] then seen[name] = true; names[#names + 1] = { name, more == '/' } end
      end
    end
    table.sort(names, function (a, b) return a[1] < b[1] end)
    for _, n in ipairs(names) do
      local r = cb(n[1], { isDirectory = n[2] })
      if r ~= nil then return r end
    end
  end

  local function parseIni(text)
    local data, sec = {}, nil
    for line in tostring(text):gmatch('[^\r\n]+') do
      local s = line:match('^%s*%[(.-)%]')
      if s then sec = {}; data[s] = sec
      elseif sec then
        local k, v = line:match('^%s*([%w_]+)%s*=%s*(.-)%s*$')
        if k then sec[k] = v end
      end
    end
    return {
      get = function (_, section, key, default)
        local v = data[section] and data[section][key]
        if v == nil then return default end
        if type(default) == 'number' then return tonumber(v) or default end
        return v
      end,
    }
  end

  ac = {
    FolderID = { ExtCfgUser = 1, ExtRoot = 2, Root = 3 },
    CSPModuleID = { WeatherFX = 1 },
    getFolder = function (id) return ({ 'C:/docs/cfg/extension', 'C:/ac/extension', 'C:/ac' })[id] end,
    log = function (s) logs[#logs + 1] = tostring(s) end,
    warn = function (s) logs[#logs + 1] = 'WARN ' .. tostring(s) end,
    checksumSHA256 = function (data) return host.sha256(data) end,
    INIConfig = { parse = parseIni },
  }
  web = {
    get = function (url, cb)
      M.queue[#M.queue + 1] = function ()
        local body = M.remote[url]
        if body then cb(nil, { status = 200, body = body }) else cb(nil, { status = 404, body = '' }) end
      end
    end,
  }
end

---Delivers every queued web response.
function M.pump()
  while #M.queue > 0 do table.remove(M.queue, 1)() end
end

---Adds the in-game drawing and UI API on top of install(), for running filter.lua itself.
---@param opts {dir: string, settings: table?, ui: table?, slide: table?, hdrEmpty: boolean?, keepFiles: boolean?, compileFrames: integer?, templates: table?, pure: table?}
function M.installGame(host, opts)
  M.install(host, opts.keepFiles and M.fs or nil)
  M.passes, M.texts, M.settingsWindow = {}, {}, nil
  local function v2(x, y) return { x = x or 0, y = y or 0 } end
  vec2, rgbm, script = v2, function (...) return { ... } end, {}
  local sim = { cameraFOV = 56, isVRMode = false, isCustomVideoMode = false, isInMainMenu = false, isPaused = false, isReplayActive = false }
  M.sim = sim
  ac.dirname = function () return opts.dir end
  ac.getSim = function () return sim end
  ac.getPatchVersionCode = function () return 4302 end
  ac.getPatchVersion = function () return '0.3.1' end
  ac.checksumXXH = function (s) return #s end
  ac.setDirectPass = function () end
  ac.setFrameData = function () end
  ac.getCameraFOV = function () return 56 end
  ac.getSubpixelOffset = function () return v2() end
  ac.isTripleModeActive = function () return false end
  ac.getTripleScreenViewport = function () end
  ac.isWeatherFxActive = function () return false end
  ac.INIConfig.cspModule = function () return { get = function (_, _, _, d) return d end } end
  ac.INIConfig.scriptSettings = function ()
    return {
      mapSection = function (_, name, map)
        local r = {}
        for k, v in pairs(map) do r[k] = v end
        for k, v in pairs((opts.settings or {})[name] or {}) do r[k] = v end
        return r
      end,
    }
  end
  for name, code in pairs(opts.templates or {}) do M.fs['C:/ac/extension/internal/shader-tpl/' .. name] = code end
  local function canvas()
    local c = {}
    function c:updateSceneWithShader(p)
      if M.failAO then error('AO failed') end
      M.passes[#M.passes + 1] = p
      return true
    end
    function c:updateWithShader(p)
      if p.pure then return M.pureCompiled ~= false end
      M.passes[#M.passes + 1] = p
      return true
    end
    function c:mipsUpdate() end
    function c:clear() end
    function c:dispose() c.disposed = true end
    function c:accessData(cb)
      if opts.hdrEmpty then cb(nil, { floatValue = function () return math.log(1e-4) end, dispose = function () end }) end
    end
    return c
  end
  -- opts.pure: Pure is the WeatherFX, and its bridge calls opts.pure.update.
  M.failAO, M.pureCompiled = nil, nil
  if opts.pure then
    ac.isWeatherFxActive = function () return true end
    ac.INIConfig.cspModule = function () return { get = function () return 'pure' end } end
    M.fs['C:/ac/extension/lua/pp-filters/pure/filter.lua'] = '-- pure'
  end
  M.dofile = M.dofile or dofile
  dofile = function (path)
    if opts.pure and tostring(path):find('pp-filters/pure/filter.lua', 1, true) then
      script.update = opts.pure.update
      return
    end
    return M.dofile(path)
  end
  -- A shader drawn with async = true is "compiling" for its first opts.compileFrames calls.
  local calls = {}
  local function finalDraw(p)
    calls[p] = (calls[p] or 0) + 1
    if p.async and calls[p] <= (opts.compileFrames or 0) then return false end
    M.lastFinal = p
    return true
  end
  render = {
    fullscreenPass = function (p) return finalDraw(p) end,
    BlendMode = { Opaque = 1 }, DepthMode = { Off = 1 }, AntialiasingMode = { None = 0 },
    TextureFormat = { R16G16 = { Float = 34 }, R16G16B16A16 = { Float = 10 }, R32 = { Float = 41 } },
  }
  local press = opts.ui or {}
  ui = {
    windowSize = function () return v2(1920, 1080) end,
    ExtraCanvas = canvas,
    renderShader = function (p) return finalDraw(p) end,
    drawImage = function () end,
    addSettings = function (_, cb) M.settingsWindow = cb end,
    checkbox = function (label) return press[label] == true end,
    slider = function (label, value)
      local to = (opts.slide or {})[label]
      if to ~= nil and to ~= value then return to, true end
      return value, false
    end,
    button = function (label) return press[label] == true end,
    text = function (s) M.texts[#M.texts + 1] = s end,
    textWrapped = function (s) M.texts[#M.texts + 1] = s end,
    header = function (s) M.texts[#M.texts + 1] = s end,
    sameLine = function () end,
    itemHovered = function () return true end,
    setTooltip = function () end,
  }
  M.press = press
end

return M
