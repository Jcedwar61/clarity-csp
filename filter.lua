--[[
  Clarity: a CSP scriptable post-processing filter. This file is the stable loader.

  It deliberately does very little, so it almost never needs to change:
    1. probes the installed CSP: APIs (lib/caps.lua) and shader templates;
    2. detects a CSP upgrade or downgrade since the last run (lib/guard.lua);
    3. loads the effect pipeline from core/main.lua;
    4. when the CSP version changed, immediately asks the updater for the release built
       for that CSP (lib/updater.lua), and hot-reloads the new core in the same session;
    5. if freshly installed code fails to load, rolls the files back and keeps running.

  Lua functions like script.update are bound by CSP on first call, so script.update
  only forwards to whatever core is currently loaded.
]]

local function scriptDir()
  local d
  if type(ac.dirname) == 'function' then
    local ok, v = pcall(ac.dirname)
    if ok and type(v) == 'string' and v ~= '' then d = v end
  end
  if not d and type(ac.getFolder) == 'function' and ac.FolderID and ac.FolderID.ExtRoot then
    d = ac.getFolder(ac.FolderID.ExtRoot) .. '/lua/pp-filters/clarity'
  end
  d = (d or '.'):gsub('\\', '/'):gsub('/+$', '')
  -- Relative paths only: C:/... and network shares (//server/...) are complete already.
  if not d:match('^%a:') and d:sub(1, 1) ~= '/' and type(ac.getFolder) == 'function' and ac.FolderID and ac.FolderID.Root then
    d = ac.getFolder(ac.FolderID.Root):gsub('\\', '/') .. '/' .. d
  end
  return d
end

local DIR = scriptDir()

-- Always load fresh from disk (no require cache), so reloads pick up new files.
local function loadLib(name)
  local ok, m = pcall(dofile, DIR .. '/' .. name .. '.lua')
  if ok and type(m) == 'table' then return m end
  local ok2, m2 = pcall(require, name)
  if ok2 and type(m2) == 'table' then return m2 end
  error('Clarity: cannot load ' .. name .. ': ' .. tostring(m))
end

local caps = loadLib('lib/caps')
local storeLib = loadLib('lib/store')
local guard = loadLib('lib/guard')
local updater = loadLib('lib/updater')
local okPure, purehost = pcall(loadLib, 'lib/purehost')
if not okPure then
  purehost = {
    available = false,
    status = 'Pure host module missing: ' .. tostring(purehost),
    init = function () end,
    drawDirect = function () return false end,
  }
end

local C = caps.probe()

if not C.canDrawFinal then
  ac.warn('Clarity: this CSP build has no way for Lua filters to draw (no render.fullscreenPass or ui.renderShader). Filter disabled.')
  if type(ac.setFilterActive) == 'function' then ac.setFilterActive(false) end
  return
end

-- Host Pure's LDR filter bridge when Pure is the active WeatherFX, so nothing of Pure is lost.
local function readPureSetting()
  if not C.scriptSettings then return true end
  local ok, ini = pcall(ac.INIConfig.scriptSettings)
  if not ok or not ini then return true end
  local okS, m = pcall(ini.mapSection, ini, 'CLARITY_PURE', { HOST = true })
  if okS and m and m.HOST ~= nil then return m.HOST ~= false end
  return true
end
purehost.init(C, readPureSetting())

-- Prefer the direct path (no IMGUI overhead) when this build offers it. When hosting Pure,
-- use the same IMGUI path as Pure's own bridge so it can always draw directly as a fallback.
local useFullscreen = C.fullscreenPass and C.directPass and not purehost.available
if not useFullscreen and not C.uiRenderShader then useFullscreen = C.fullscreenPass end

-- Adapt to the installed CSP's shader templates before anything compiles.
caps.probeTemplates(C, useFullscreen)
if C.templateBad then useFullscreen = false end
if useFullscreen and C.directPass then pcall(ac.setDirectPass, true) end

-- ---------------------------------------------------------------------------
-- Versions and CSP change detection
-- ---------------------------------------------------------------------------

local function clarityVersion()
  local v = updater.readVersion(DIR)
  return v
end

local function guardKey()
  return tostring(C.build) .. ':' .. tostring(C.tplHash) .. ':' .. clarityVersion()
end

guard.init(C, guardKey(), C.build, C.buildName, storeLib)

local env = {
  dir = DIR,
  caps = caps,
  guard = guard,
  updater = updater,
  C = C,
  useFullscreen = useFullscreen,
  pure = purehost,
  store = storeLib,
}

if guard.cspDirection == 'upgrade' or guard.cspDirection == 'downgrade' then
  env.cspChangeBase = string.format('CSP %s detected: %s (build %s) -> %s (build %s).',
    guard.cspDirection,
    guard.previousBuildName ~= '' and guard.previousBuildName or '?', tostring(guard.previousBuild),
    C.buildName, tostring(C.build))
  env.cspChange = env.cspChangeBase .. ' Clarity re-adapted to it and is re-testing its effects.'
  ac.log('Clarity: ' .. env.cspChange)
end

-- ---------------------------------------------------------------------------
-- Updater settings (read here, so they survive core reloads)
-- ---------------------------------------------------------------------------

local function readUpdateSettings()
  local s = { updateUrl = '', updateOnCspChange = true, updateIntervalHours = 24 }
  if not C.scriptSettings then return s end
  local ok, ini = pcall(ac.INIConfig.scriptSettings)
  if not ok or not ini then return s end
  local okS, m = pcall(ini.mapSection, ini, 'CLARITY_UPDATES', {
    URL = '', CHECK_ON_CSP_CHANGE = true, CHECK_INTERVAL_HOURS = 24,
  })
  if okS and m then
    s.updateUrl = tostring(m.URL or ''):match('^%s*(.-)%s*$')
    s.updateOnCspChange = m.CHECK_ON_CSP_CHANGE
    s.updateIntervalHours = tonumber(m.CHECK_INTERVAL_HOURS) or 24
  end
  return s
end

-- ---------------------------------------------------------------------------
-- Core loading and hot reload
-- ---------------------------------------------------------------------------

local impl, implError

local function loadCore()
  local ok, factory = pcall(dofile, DIR .. '/core/main.lua')
  if not ok or type(factory) ~= 'function' then return nil, tostring(factory) end
  local ok2, inst = pcall(factory, env)
  if not ok2 or type(inst) ~= 'table' or type(inst.update) ~= 'function' then return nil, tostring(inst) end
  return inst
end

if C.templateBad then
  -- This CSP's draw template lacks what Clarity's shaders need: never compile them here.
  -- The image passes through untouched; the updater can still fetch a release for this
  -- CSP, which takes effect next session (template checks live in lib/caps.lua).
  implError = 'installed CSP draw template is incompatible; passing image through'
else
  impl, implError = loadCore()
end
if not impl then ac.warn('Clarity: core not running: ' .. tostring(implError)) end

local reloadReason

updater.init(C, DIR, readUpdateSettings(), C.build, function (reason)
  reloadReason = reason or 'Updated'
end, storeLib)

local function hotReload()
  if C.templateBad then
    updater.status = updater.status .. ' Restart the session to apply.'
    return
  end
  -- Save a setting moved a moment ago before the new core reads the settings.
  if impl and type(impl.flush) == 'function' then pcall(impl.flush) end
  local newImpl, err = loadCore()
  local isUpdate = reloadReason ~= 'Rolled back'
  if not newImpl then
    isUpdate = false
    ac.warn('Clarity: new core failed to load (' .. tostring(err) .. '), rolling back')
    local rolledBack = updater.rollback(true)
    updater.status = 'Update failed to load ' .. (rolledBack and 'and was rolled back: ' or 'and could not be rolled back: ') .. tostring(err)
    newImpl, err = loadCore()
  end
  if newImpl then
    if impl and type(impl.dispose) == 'function' then pcall(impl.dispose) end
    impl, implError = newImpl, nil
    guard.rekey(guardKey())
    if env.cspChangeBase then
      env.cspChange = env.cspChangeBase .. (isUpdate and ' Clarity updated itself to ' or ' Clarity went back to ')
        .. clarityVersion() .. (isUpdate and ' for this CSP.' or '.')
    end
    ac.log('Clarity: core reloaded (' .. tostring(reloadReason) .. '), version ' .. clarityVersion())
  else
    implError = err
  end
end

-- ---------------------------------------------------------------------------
-- Frame loop
-- ---------------------------------------------------------------------------

local passthroughParams = {
  blendMode = caps.enum('render.BlendMode.Opaque', nil),
  depthMode = caps.enum('render.DepthMode.Off', nil),
  textures = { txInput = 'dynamic::screen' },
  shader = 'float4 main(PS_IN pin) { return float4(txInput.SampleLevel(samLinearClamp, pin.Tex, 0).rgb, 1); }',
}

local function passthrough()
  local size = ui.windowSize()
  if C.templateBad or not (useFullscreen or C.uiRenderShader) then
    if C.drawImage then pcall(ui.drawImage, 'dynamic::screen', vec2(0, 0), size) end
    return
  end
  if useFullscreen then
    pcall(render.fullscreenPass, passthroughParams)
  else
    passthroughParams.p1, passthroughParams.p2, passthroughParams.depthMode = vec2(0, 0), size, nil
    pcall(ui.renderShader, passthroughParams)
  end
end

---CSP reloads the filter when an update replaces its files, so only do that when nobody is driving.
local function safeToUpdate()
  local ok, v = pcall(function ()
    local sim = ac.getSim()
    return sim.isInMainMenu or sim.isPaused or sim.isReplayActive
  end)
  return not ok or v == true -- a CSP without these fields: don't hold updates back forever
end

local lastWarnTime, lastWarnText = -1e9, nil
local function warnThrottled(msg)
  local now = os.clock()
  if msg == lastWarnText and now - lastWarnTime < 10 then return end
  lastWarnTime, lastWarnText = now, msg
  ac.warn(msg)
end

local frames = 0
local FIRST_CHECK_FRAME = 30        -- ~0.5 s after load: react to a CSP change right away
local PERIODIC_CHECK_FRAMES = 36000 -- ~10 min: the updater decides itself if a check is due

function script.update(dt)
  frames = frames + 1

  if reloadReason then
    pcall(hotReload)
    reloadReason = nil
  end

  if impl then
    local ok, err = pcall(impl.update, dt)
    if not ok then
      warnThrottled('Clarity: frame error: ' .. tostring(err))
      if not (purehost.available and purehost.drawDirect(dt)) then
        if type(impl.bypass) == 'function' then pcall(impl.bypass, ui.windowSize()) else passthrough() end
      end
    end
  elseif not (purehost.available and purehost.drawDirect(dt)) then
    passthrough() -- otherwise Clarity can't run, but Pure still gets the screen: nothing lost
  end

  if frames == FIRST_CHECK_FRAME or frames % PERIODIC_CHECK_FRAMES == 0 then
    pcall(updater.check, false)
  end
  if updater.waiting() then updater.tick(safeToUpdate()) end
end

-- ---------------------------------------------------------------------------
-- Settings window: registered once, draws whatever core is loaded
-- ---------------------------------------------------------------------------

if C.feature.panel then
  pcall(ui.addSettings, {
    id = 'clarity_settings',
    name = 'Clarity',
    size = { default = vec2(440, 640), min = vec2(320, 300) },
  }, function ()
    if impl and type(impl.panel) == 'function' then
      local ok, err = pcall(impl.panel)
      if not ok then ui.text('Panel error: ' .. tostring(err)) end
    else
      ui.text('Clarity core is not loaded: ' .. tostring(implError))
      ui.text('Updater: ' .. tostring(updater.status))
      if type(ui.button) == 'function' and updater.enabled() and ui.button('Check for updates now') then
        updater.check(true)
      end
    end
  end)
end
