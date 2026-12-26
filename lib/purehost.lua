--[[
  Clarity: Pure compatibility host.

  CSP runs one scriptable PP filter at a time. Pure uses that slot for its LDR filter
  bridge (extension/lua/pp-filters/pure), which runs the LDR effects Pure selects
  (spice effects, C13 / SimCoach / ExilitayRealism add-ons, calibration, curved screen...).
  Switching the slot to Clarity would normally drop all of that.

  Instead, Clarity runs Pure's own, unmodified bridge as a stage of its pipeline:
    - the bridge is loaded from Pure's install at runtime (nothing of Pure is copied);
    - while it runs, its final `ui.renderShader` draw goes into a canvas instead of the screen;
    - Clarity then applies its own effects on top of Pure's finished image.
  If that ever fails, Clarity steps aside and lets Pure draw straight to the screen,
  so Pure's output is never lost (see `drawDirect`).
]]

local purehost = {
  available = false,
  status = 'Not checked',
  wfx = '',
}

local C, canvas, canvasW, canvasH, pureScript
local captured = false -- the canvas holds a finished image

local function activeWeatherFX()
  local impl = ''
  if C.isFn('ac.INIConfig.cspModule') and ac.CSPModuleID and ac.CSPModuleID.WeatherFX then
    local ok, ini = pcall(ac.INIConfig.cspModule, ac.CSPModuleID.WeatherFX)
    if ok and ini then impl = tostring(ini:get('BASIC', 'IMPLEMENTATION', '') or '') end
  end
  if impl == '' and C.isFn('ac.INIConfig.load') and ac.FolderID and ac.FolderID.ExtCfgUser then
    local ok, ini = pcall(ac.INIConfig.load, ac.getFolder(ac.FolderID.ExtCfgUser) .. '/weather_fx.ini')
    if ok and ini then impl = tostring(ini:get('BASIC', 'IMPLEMENTATION', '') or '') end
  end
  return impl
end

---@param enabled boolean @CLARITY_PURE/HOST setting.
function purehost.init(capsTable, enabled)
  C = capsTable
  if not enabled then
    purehost.status = 'Disabled in settings'
    return purehost
  end
  if not (C.extraCanvas and C.canvasShader and C.uiRenderShader) then
    purehost.status = 'Unavailable: this CSP lacks canvas shader drawing'
    return purehost
  end

  if C.isFn('ac.isWeatherFxActive') then
    local ok, on = pcall(ac.isWeatherFxActive)
    if ok and on == false then
      purehost.status = 'WeatherFX is off, so Pure is not running'
      return purehost
    end
  end
  purehost.wfx = activeWeatherFX()
  if not purehost.wfx:lower():find('pure', 1, true) then
    purehost.status = 'Pure is not the active WeatherFX (' .. (purehost.wfx ~= '' and purehost.wfx or 'none') .. ')'
    return purehost
  end

  local bridgeDir = ac.getFolder(ac.FolderID.ExtRoot) .. '/lua/pp-filters/pure'
  local bridge = bridgeDir .. '/filter.lua'
  if not (C.ioExists and io.fileExists(bridge)) then
    purehost.status = 'Pure LDR bridge not found at extension/lua/pp-filters/pure'
    return purehost
  end

  -- Pure's bridge defines `script.update`; give it its own `script` table while it loads.
  local realScript = script
  script = {}
  local ok, err = pcall(dofile, bridge)
  pureScript = script
  script = realScript

  if not ok then
    purehost.status = 'Pure LDR bridge failed to load: ' .. tostring(err)
    return purehost
  end
  if type(pureScript.update) ~= 'function' then
    purehost.status = 'Pure LDR bridge has no update function (unsupported Pure version)'
    return purehost
  end

  -- Pure's bridge resets itself by writing a dummy file into "its own" folder, which it finds
  -- via ac.dirname() - that would be Clarity's folder here, and any write there makes CSP
  -- reload Clarity. Point it back at Pure's folder. (Pure re-sends its filter selection
  -- through its connection, so no reload is needed for that.)
  if rawget(_G, '__pure__luafilter_path') ~= nil then
    _G.__pure__luafilter_path = bridgeDir:gsub('/', '\\')
  end

  purehost.available = true
  purehost.version = rawget(_G, '__PurePPfilter_version')
  purehost.status = 'Hosting Pure LDR filters (' .. purehost.wfx .. ')'
  return purehost
end

local function ensureCanvas(size)
  local w, h = math.max(1, math.floor(size.x)), math.max(1, math.floor(size.y))
  if canvas and w == canvasW and h == canvasH then return canvas end
  if canvas and type(canvas.dispose) == 'function' then pcall(canvas.dispose, canvas) end
  canvas, captured = nil, false
  local fmt = render.TextureFormat and render.TextureFormat.R16G16B16A16 and render.TextureFormat.R16G16B16A16.Float
  local okC, c
  if fmt then okC, c = pcall(ui.ExtraCanvas, vec2(w, h), 1, render.AntialiasingMode and render.AntialiasingMode.None or 0, fmt) end
  if not okC or not c then okC, c = pcall(ui.ExtraCanvas, vec2(w, h), 1) end
  if okC and c then canvas, canvasW, canvasH = c, w, h end
  return canvas
end

---Runs Pure's bridge with its final draw redirected into a canvas, and returns that canvas.
---Raises an error if redirection isn't possible (the caller then uses drawDirect).
function purehost.render(dt, size)
  local target = ensureCanvas(size)
  if not target then error('could not create Pure capture canvas') end
  local original = ui.renderShader
  local draws = 0
  ui.renderShader = function (params)
    draws = draws + 1
    local drawn = target:updateWithShader(params)
    if drawn ~= false then captured = true end
    return drawn
  end
  if ui.renderShader == original then error('ui.renderShader cannot be redirected on this CSP') end
  local ok, err = pcall(pureScript.update, dt)
  ui.renderShader = original
  if not ok then error(err, 0) end
  -- Pure's bridge draws every frame (at minimum a pass-through), so zero captured draws
  -- means it drew around the redirect: the caller then hands the screen back to Pure.
  if draws == 0 then
    purehost.missedFrames = (purehost.missedFrames or 0) + 1
    if purehost.missedFrames >= 30 then error('Pure drew outside the capture', 0) end
    return 'dynamic::screen'
  end
  purehost.missedFrames = 0
  -- Pure's shader is still compiling and the canvas is empty: the plain image, not a black one.
  if not captured then return 'dynamic::screen' end
  return target
end

---Lets Pure draw straight to the screen, exactly as if it had the PP filter slot itself.
function purehost.drawDirect(dt)
  if pureScript and type(pureScript.update) == 'function' then
    local ok, err = pcall(pureScript.update, dt)
    if not ok then purehost.status = 'Pure LDR bridge error: ' .. tostring(err) end
    return ok
  end
  return false
end

function purehost.dispose()
  if canvas and type(canvas.dispose) == 'function' then pcall(canvas.dispose, canvas) end
  canvas = nil
end

return purehost
