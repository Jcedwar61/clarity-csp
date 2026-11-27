--[[
  Clarity core: the hot-reloadable part of the filter (pipeline, settings, panel contents).
  Loaded by filter.lua; replaced live when the updater installs a new release.

  Pipeline (each stage optional, feature-detected and crash-guarded):
    1. Depth AO (half-res)       -> contact shadows CSP lacks without Extra FX
    2. HDR metering + adaptation -> smooth, asymmetric eye adaptation      (HDR mode)
    3. Bloom prefilter + mips    -> wide, firefly-free bloom              (HDR mode)
    4. Final composite: AgX tonemap (HDR mode) -> CAS sharpen -> deband -> AO -> dither

  Returns a factory: function(env) -> { update = fn(dt), panel = fn(), dispose = fn() }
]]

return function (env)

local DIR, caps, guard, updater, C = env.dir, env.caps, env.guard, env.updater, env.C
local useFullscreen = env.useFullscreen

local BLEND_OPAQUE = caps.enum('render.BlendMode.Opaque', nil)
local DEPTH_OFF = caps.enum('render.DepthMode.Off', nil)
local AA_NONE = caps.enum('render.AntialiasingMode.None', 0)
local FMT_RG16F = caps.enum('render.TextureFormat.R16G16.Float', nil)
local FMT_RGBA16F = caps.enum('render.TextureFormat.R16G16B16A16.Float', nil)
local FMT_R32F = caps.enum('render.TextureFormat.R32.Float', nil)

local function shaderSource(name)
  if C.ioLoad then
    local ok, src = pcall(io.load, DIR .. '/shaders/' .. name)
    if ok and type(src) == 'string' and #src > 0 then return src end
  end
  return 'shaders/' .. name
end

local SRC = {
  ao = shaderSource('ao.fx'),
  lum = shaderSource('lum.fx'),
  adapt = shaderSource('adapt.fx'),
  bloom = shaderSource('bloom.fx'),
  final = shaderSource('final.fx'),
}

-- ---------------------------------------------------------------------------
-- Settings: Content Manager INI, with optional live overrides from the in-game panel
-- ---------------------------------------------------------------------------

local DEFAULTS = {
  sharpen = true, sharpenStrength = 0.45,
  deband = true, debandThreshold = 0.012, debandRange = 14, dither = 1,
  ao = true, aoStrength = 0.6, aoRadius = 0.6, aoIntensity = 1.6, aoBias = 0.08, aoMaxDistance = 150,
  hdr = false, hdrExposure = 0, hdrKey = 0.18, hdrExpMin = 0.03, hdrExpMax = 8,
  hdrAdaptUp = 3, hdrAdaptDown = 1.2, hdrContrast = 1.1, hdrSaturation = 1.1,
  bloom = true, bloomStrength = 0.06, bloomThreshold = 1.0,
  updateUrl = '', updateOnCspChange = true, updateIntervalHours = 24,
}

local LIVE_KEYS = {}
for k in pairs(DEFAULTS) do
  if not k:find('^update') then LIVE_KEYS[k] = true end
end

local function copyTable(t)
  local r = {}
  for k, v in pairs(t) do r[k] = v end
  return r
end

local function readIni()
  local c = copyTable(DEFAULTS)
  if not C.scriptSettings then return c end
  local ok, ini = pcall(ac.INIConfig.scriptSettings)
  if not ok or not ini then return c end
  local function section(name, map)
    local okS, s = pcall(ini.mapSection, ini, name, map)
    return okS and s or map
  end
  local s = section('CLARITY_SHARPEN', { ENABLED = c.sharpen, STRENGTH = c.sharpenStrength })
  c.sharpen, c.sharpenStrength = s.ENABLED, s.STRENGTH
  s = section('CLARITY_DEBAND', { ENABLED = c.deband, THRESHOLD = c.debandThreshold, RANGE = c.debandRange, DITHER = c.dither })
  c.deband, c.debandThreshold, c.debandRange, c.dither = s.ENABLED, s.THRESHOLD, s.RANGE, s.DITHER
  s = section('CLARITY_AO', { ENABLED = c.ao, STRENGTH = c.aoStrength, RADIUS = c.aoRadius, INTENSITY = c.aoIntensity,
    BIAS = c.aoBias, MAX_DISTANCE = c.aoMaxDistance })
  c.ao, c.aoStrength, c.aoRadius, c.aoIntensity, c.aoBias, c.aoMaxDistance =
    s.ENABLED, s.STRENGTH, s.RADIUS, s.INTENSITY, s.BIAS, s.MAX_DISTANCE
  s = section('CLARITY_HDR', { ENABLED = c.hdr, EXPOSURE = c.hdrExposure, KEY = c.hdrKey, EXPOSURE_MIN = c.hdrExpMin,
    EXPOSURE_MAX = c.hdrExpMax, ADAPT_UP = c.hdrAdaptUp, ADAPT_DOWN = c.hdrAdaptDown, CONTRAST = c.hdrContrast,
    SATURATION = c.hdrSaturation, BLOOM = c.bloom, BLOOM_STRENGTH = c.bloomStrength, BLOOM_THRESHOLD = c.bloomThreshold })
  c.hdr, c.hdrExposure, c.hdrKey, c.hdrExpMin, c.hdrExpMax = s.ENABLED, s.EXPOSURE, s.KEY, s.EXPOSURE_MIN, s.EXPOSURE_MAX
  c.hdrAdaptUp, c.hdrAdaptDown, c.hdrContrast, c.hdrSaturation = s.ADAPT_UP, s.ADAPT_DOWN, s.CONTRAST, s.SATURATION
  c.bloom, c.bloomStrength, c.bloomThreshold = s.BLOOM, s.BLOOM_STRENGTH, s.BLOOM_THRESHOLD
  s = section('CLARITY_UPDATES', { URL = c.updateUrl, CHECK_ON_CSP_CHANGE = c.updateOnCspChange, CHECK_INTERVAL_HOURS = c.updateIntervalHours })
  c.updateUrl = tostring(s.URL or ''):match('^%s*(.-)%s*$')
  c.updateOnCspChange, c.updateIntervalHours = s.CHECK_ON_CSP_CHANGE, s.CHECK_INTERVAL_HOURS
  return c
end

local iniCfg = readIni()
local cfg = copyTable(iniCfg)

local live
if env.store then
  -- File-backed store outside the folders CSP watches (ac.storage might be saved next to the
  -- filter's settings file, and any change there makes CSP reload the filter).
  local layout = { useLive = false }
  for k in pairs(LIVE_KEYS) do layout[k] = iniCfg[k] end
  local ok, s = pcall(env.store.open, 'live', layout)
  if ok and s then live = s end
end
if live and live.useLive then
  for k in pairs(LIVE_KEYS) do
    if live[k] ~= nil then cfg[k] = live[k] end
  end
end

local function markLive()
  if not live then return end
  live.useLive = true
  for k in pairs(LIVE_KEYS) do live[k] = cfg[k] end
end

local function useIniSettings()
  if live then live.useLive = false end
  cfg = copyTable(iniCfg)
end

-- ---------------------------------------------------------------------------
-- Canvases
-- ---------------------------------------------------------------------------

local function newCanvas(size, mips, fmt)
  local ok, c
  if fmt then ok, c = pcall(ui.ExtraCanvas, size, mips, AA_NONE, fmt) end
  if not ok or not c then ok, c = pcall(ui.ExtraCanvas, size, mips) end
  if ok and c then return c end
  return nil
end

local function disposeCanvas(c)
  if c and type(c.dispose) == 'function' then pcall(c.dispose, c) end
end

local res = { w = 0, h = 0 }
local cv = {} -- ao, lum, adaptA, adaptB, bloom
local ready = { ao = false, lum = false, adapt = 0, bloom = false }
local adaptIndex = 0

local function ensureCanvases(size, wantAO, wantHDR, wantBloom)
  local w, h = math.max(1, math.floor(size.x)), math.max(1, math.floor(size.y))
  if w ~= res.w or h ~= res.h then
    disposeCanvas(cv.ao); disposeCanvas(cv.bloom)
    cv.ao, cv.bloom = nil, nil
    ready.ao, ready.bloom = false, false
    res.w, res.h = w, h
  end
  local half = vec2(math.max(1, math.floor(w / 2)), math.max(1, math.floor(h / 2)))
  if wantAO and not cv.ao then
    cv.ao = newCanvas(half, 1, FMT_RG16F)
    if cv.ao then pcall(cv.ao.clear, cv.ao, rgbm(1, 1000, 0, 1)) end
  end
  if wantHDR and not cv.lum then
    cv.lum = newCanvas(vec2(128, 128), 8, FMT_RG16F)
    cv.adaptA = newCanvas(vec2(1, 1), 1, FMT_R32F)
    cv.adaptB = newCanvas(vec2(1, 1), 1, FMT_R32F)
    ready.lum, ready.adapt = false, 0
  end
  if wantBloom and not cv.bloom then
    cv.bloom = newCanvas(half, 6, FMT_RGBA16F)
    ready.bloom = false
  end
  -- Free memory for features that got switched off.
  if not wantAO and cv.ao then disposeCanvas(cv.ao); cv.ao = nil; ready.ao = false end
  if not wantBloom and cv.bloom then disposeCanvas(cv.bloom); cv.bloom = nil; ready.bloom = false end
  if not wantHDR and cv.lum then
    disposeCanvas(cv.lum); disposeCanvas(cv.adaptA); disposeCanvas(cv.adaptB)
    cv.lum, cv.adaptA, cv.adaptB = nil, nil, nil
    ready.lum, ready.adapt = false, 0
  end
end

local function drew(r) return r ~= false end

-- ---------------------------------------------------------------------------
-- Passes
-- ---------------------------------------------------------------------------

local frame = 0

local aoParams = {
  async = true,
  textures = { txSceneDepth = 'dynamic::depth' },
  values = {
    gTanHalfFov = vec2(1, 1), gTexel = vec2(0, 0), gJitter = vec2(0, 0),
    gRadius = 0.6, gBias = 0.08, gIntensity = 1.6, gMaxDistance = 150, gFrame = 0,
  },
  shader = SRC.ao,
}

local function runAO(sim, size)
  local fov = sim.cameraFOV
  if C.cameraFOV then
    local ok, v = pcall(ac.getCameraFOV)
    if ok and type(v) == 'number' then fov = v end
  end
  fov = math.max(5, math.min(170, fov or 56))
  local tanY = math.tan(math.rad(fov) * 0.5)
  local v = aoParams.values
  v.gTanHalfFov = vec2(tanY * size.x / size.y, tanY)
  v.gTexel = vec2(1 / size.x, 1 / size.y)
  v.gJitter = C.subpixelOffset and ac.getSubpixelOffset() or vec2(0, 0)
  v.gRadius = cfg.aoRadius
  v.gBias = cfg.aoBias
  v.gIntensity = cfg.aoIntensity
  v.gMaxDistance = cfg.aoMaxDistance
  v.gFrame = frame % 64
  if drew(cv.ao:updateSceneWithShader(aoParams)) then ready.ao = true end
end

local lumParams = {
  async = true,
  textures = { txHdr = 'dynamic::hdr' },
  values = { gTexel = vec2(1 / 128, 1 / 128) },
  shader = SRC.lum,
}

local adaptParams = {
  async = true,
  textures = { txLum = false, txPrev = false },
  values = { gLumMip = 7, gDt = 0, gSpeedUp = 3, gSpeedDown = 1.2, gReset = 1 },
  shader = SRC.adapt,
}

local bloomParams = {
  async = true,
  textures = { txHdr = 'dynamic::hdr', txAdapt = false },
  values = { gTexel = vec2(0, 0), gKey = 0.18, gExposureMin = 0.03, gExposureMax = 8, gExposureMul = 1, gThreshold = 1 },
  shader = SRC.bloom,
}

local function currentAdapt()
  return adaptIndex == 0 and cv.adaptA or cv.adaptB
end

local function runHDR(dt)
  if drew(cv.lum:updateWithShader(lumParams)) then
    cv.lum:mipsUpdate()
    ready.lum = true
  end
  if not ready.lum then return end
  local target = adaptIndex == 0 and cv.adaptB or cv.adaptA
  local prev = currentAdapt()
  adaptParams.textures.txLum = cv.lum
  adaptParams.textures.txPrev = prev
  local v = adaptParams.values
  v.gDt = math.max(0, math.min(dt or 0, 0.25))
  v.gSpeedUp = cfg.hdrAdaptUp
  v.gSpeedDown = cfg.hdrAdaptDown
  v.gReset = ready.adapt < 2 and 1 or 0
  if drew(target:updateWithShader(adaptParams)) then
    adaptIndex = 1 - adaptIndex
    ready.adapt = ready.adapt + 1
  end
end

local function runBloom(size)
  bloomParams.textures.txAdapt = currentAdapt()
  local v = bloomParams.values
  v.gTexel = vec2(1 / size.x, 1 / size.y)
  v.gKey = cfg.hdrKey
  v.gExposureMin = cfg.hdrExpMin
  v.gExposureMax = cfg.hdrExpMax
  v.gExposureMul = 2 ^ cfg.hdrExposure
  v.gThreshold = cfg.bloomThreshold
  if drew(cv.bloom:updateWithShader(bloomParams)) then
    cv.bloom:mipsUpdate()
    ready.bloom = true
  end
end

-- Detects a build where `dynamic::hdr` exists as a name but delivers no data (would give a black screen).
local hdrProbe = { lastCheck = 0, emptyHits = 0, busy = false }
local function checkHdrSignal()
  if not FMT_R32F or hdrProbe.busy or ready.adapt < 10 then return end
  local now = os.clock()
  if now - hdrProbe.lastCheck < 2 then return end
  hdrProbe.lastCheck = now
  local c = currentAdapt()
  if not c or type(c.accessData) ~= 'function' then return end
  hdrProbe.busy = true
  pcall(c.accessData, c, function (err, data)
    hdrProbe.busy = false
    if err or not data then return end
    local ok, value = pcall(data.floatValue, data, 0, 0)
    pcall(data.dispose, data)
    if not ok or type(value) ~= 'number' then return end
    if value <= -9.15 then
      hdrProbe.emptyHits = hdrProbe.emptyHits + 1
      if hdrProbe.emptyHits >= 3 then
        guard.markBroken('hdr', 'dynamic::hdr returned an empty image on this build')
      end
    else
      hdrProbe.emptyHits = 0
    end
  end)
end

local finalCache = {}

local function finalParamsFor(defs)
  local key = (defs.CL_HDR and 'H' or '') .. (defs.CL_BLOOM and 'B' or '') .. (defs.CL_AO and 'A' or '')
    .. (defs.CL_SHARPEN and 'S' or '') .. (defs.CL_DEBAND and 'D' or '') .. (defs.CL_DITHER and 'T' or '')
  local p = finalCache[key]
  if p then return p end
  p = {
    async = true,
    blendMode = BLEND_OPAQUE,
    depthMode = DEPTH_OFF,
    defines = defs,
    textures = { txInput = 'dynamic::screen', txHdr = false, txAdapt = false, txBloom = false, txAO = false },
    values = {
      gTexel = vec2(0, 0), gAOTexel = vec2(0, 0), gFrame = 0,
      gSharpen = 0.45, gDebandThreshold = 0.012, gDebandRange = 14, gDither = 1, gAOStrength = 0.6,
      gKey = 0.18, gExposureMin = 0.03, gExposureMax = 8, gExposureMul = 1,
      gContrast = 1.1, gSaturation = 1.1, gBloomStrength = 0.06,
    },
    shader = SRC.final,
  }
  if not useFullscreen then
    p.p1 = vec2(0, 0)
    p.p2 = vec2(1, 1)
    p.depthMode = nil
  end
  finalCache[key] = p
  return p
end

local bypassParams = {
  blendMode = BLEND_OPAQUE,
  depthMode = DEPTH_OFF,
  textures = { txInput = 'dynamic::screen' },
  shader = 'float4 main(PS_IN pin) { return txInput.SampleLevel(samLinearClamp, pin.Tex, 0); }',
}
if not useFullscreen then
  bypassParams.p1 = vec2(0, 0)
  bypassParams.p2 = vec2(1, 1)
  bypassParams.depthMode = nil
end

local function drawPass(p, size)
  if not useFullscreen then p.p2 = vec2(size.x, size.y) end
  if useFullscreen then return render.fullscreenPass(p) end
  return ui.renderShader(p)
end

local function drawBypass(size, input)
  bypassParams.textures.txInput = input or 'dynamic::screen'
  local ok = pcall(drawPass, bypassParams, size)
  if not ok and C.drawImage then pcall(ui.drawImage, input or 'dynamic::screen', vec2(0, 0), size) end
end

-- ---------------------------------------------------------------------------
-- Per-frame orchestration
-- ---------------------------------------------------------------------------

local pure = env.pure
local pureOn = pure ~= nil and pure.available == true

-- 'pure' goes first: Pure's own output is tested before anything is layered on top of it.
local FEATURES = { 'pure', 'core', 'sharpen', 'deband', 'ao', 'hdr', 'bloom' }
local featureState = {}
local warnedCore = false

local function want(name, sim, triple)
  if name == 'pure' then
    if not pureOn then return false, pure and pure.status or 'not active' end
    return true, nil
  end
  if name == 'core' then return true, nil end
  if pureOn and (name == 'hdr' or name == 'bloom') then
    return false, 'off while hosting Pure (Pure does its own tonemapping)'
  end
  if not C.feature[name] then return false, (C.reason and C.reason[name]) or 'not supported by this CSP' end
  if name == 'sharpen' then return cfg.sharpen, 'off' end
  if name == 'deband' then return cfg.deband, 'off' end
  if name == 'ao' then
    if not cfg.ao then return false, 'off' end
    if sim.isVRMode then return false, 'not used in VR' end
    if sim.isCustomVideoMode then return false, 'not used in custom video modes' end
    if triple then return false, 'not used with triple screens' end
    return true, nil
  end
  if name == 'hdr' then return cfg.hdr, 'off' end
  if name == 'bloom' then
    if not cfg.hdr then return false, 'needs HDR mode' end
    return cfg.bloom, 'off'
  end
  return false, 'unknown'
end

local function decide(sim, triple)
  local active = {}
  for _, name in ipairs(FEATURES) do
    local w, why = want(name, sim, triple)
    if not w then
      guard.release(name)
      featureState[name] = why or 'off'
    elseif guard.isBroken(name) then
      featureState[name] = 'disabled: failed on CSP build ' .. tostring(C.build)
    elseif guard.canRun(name) then
      active[name] = true
      featureState[name] = guard.isVerified(name) and 'active' or 'testing on this CSP build...'
    else
      featureState[name] = 'waiting for self-test'
    end
  end
  -- Bloom depends on HDR actually running.
  if active.bloom and not active.hdr then active.bloom = nil; featureState.bloom = 'waiting for HDR' end
  return active
end

local function runFeature(name, fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then guard.markBroken(name, err) end
  return ok
end

local coreErrors = 0

local function update(dt)
  frame = frame + 1
  local sim = ac.getSim()
  local size = ui.windowSize()
  local triple = false
  if C.tripleViewport then
    local ok, v = pcall(ac.isTripleModeActive)
    triple = ok and v == true
  end

  if guard.isBroken('core') then
    if not warnedCore then
      warnedCore = true
      ac.warn('Clarity: core pass failed on this CSP build; passing image through untouched.')
    end
    if pureOn then pure.drawDirect(dt) else drawBypass(size) end
    return
  end

  -- Pure capture failed on this CSP build: Pure draws itself, Clarity stays out of the way.
  if pureOn and guard.isBroken('pure') then
    pure.drawDirect(dt)
    return
  end

  local active = decide(sim, triple)

  local input = 'dynamic::screen'
  if pureOn then
    if not active.pure then
      pure.drawDirect(dt)
      return
    end
    local okPure, captured = pcall(pure.render, dt, size)
    if not okPure or not captured then
      guard.markBroken('pure', captured)
      pure.drawDirect(dt)
      return
    end
    input = captured
  end

  ensureCanvases(size, active.ao, active.hdr, active.bloom)

  if active.ao and cv.ao then runFeature('ao', runAO, sim, size) end
  if active.hdr and cv.lum and cv.adaptA and cv.adaptB then
    if runFeature('hdr', runHDR, dt) then checkHdrSignal() end
  end
  if active.bloom and cv.bloom and ready.adapt >= 2 then runFeature('bloom', runBloom, size) end

  local hdrOn = active.hdr and ready.adapt >= 2 and not guard.isBroken('hdr')
  local defs = {
    CL_HDR = hdrOn or false,
    CL_BLOOM = (hdrOn and active.bloom and ready.bloom) or false,
    CL_AO = (active.ao and ready.ao and cv.ao ~= nil) or false,
    CL_SHARPEN = active.sharpen or false,
    CL_DEBAND = active.deband or false,
    CL_DITHER = (active.deband and cfg.dither > 0) or false,
  }

  -- Until the final pass itself has passed its self-test, just copy the (possibly Pure) image.
  if not active.core then
    drawBypass(size, input)
    guard.endFrame({ pure = pureOn })
    return
  end

  local p = finalParamsFor(defs)
  local t, v = p.textures, p.values
  t.txInput = input
  t.txHdr = defs.CL_HDR and 'dynamic::hdr' or false
  t.txAdapt = defs.CL_HDR and currentAdapt() or false
  t.txBloom = defs.CL_BLOOM and cv.bloom or false
  t.txAO = defs.CL_AO and cv.ao or false
  v.gTexel = vec2(1 / math.max(1, size.x), 1 / math.max(1, size.y))
  v.gAOTexel = vec2(2 / math.max(1, size.x), 2 / math.max(1, size.y))
  v.gFrame = frame % 1024
  v.gSharpen = cfg.sharpenStrength
  v.gDebandThreshold = math.max(0.001, cfg.debandThreshold)
  v.gDebandRange = cfg.debandRange
  v.gDither = cfg.dither
  v.gAOStrength = cfg.aoStrength
  v.gKey = cfg.hdrKey
  v.gExposureMin = cfg.hdrExpMin
  v.gExposureMax = cfg.hdrExpMax
  v.gExposureMul = 2 ^ cfg.hdrExposure
  v.gContrast = cfg.hdrContrast
  v.gSaturation = cfg.hdrSaturation
  v.gBloomStrength = cfg.bloomStrength

  local ok, result = pcall(drawPass, p, size)
  local executed = {}
  if not ok then
    drawBypass(size, input)
    if guard.pending() ~= '' then
      guard.markBroken(guard.pending(), result)
    else
      -- Don't kill the whole filter over a transient error; only after it persists.
      coreErrors = coreErrors + 1
      if coreErrors >= 30 then guard.markBroken('core', result) end
    end
  elseif result == false then
    drawBypass(size, input) -- shader still compiling in the background
    executed.pure = pureOn
  else
    coreErrors = 0
    executed.pure = pureOn
    executed.core = true
    executed.sharpen = defs.CL_SHARPEN
    executed.deband = defs.CL_DEBAND
    executed.ao = defs.CL_AO
    executed.hdr = defs.CL_HDR
    executed.bloom = defs.CL_BLOOM
  end

  guard.endFrame(executed)
end

-- ---------------------------------------------------------------------------
-- In-game settings panel contents (the window itself is registered once by filter.lua)
-- ---------------------------------------------------------------------------

local panel

if C.feature.panel then
  local function check(label, key)
    if ui.checkbox(label, cfg[key]) then
      cfg[key] = not cfg[key]
      markLive()
    end
  end

  local function slider(key, label, min, max, fmt)
    local value, changed = ui.slider('##' .. key, cfg[key], min, max, label .. ': ' .. fmt)
    if changed then
      cfg[key] = value
      markLive()
    end
  end

  local function button(label)
    return type(ui.button) == 'function' and ui.button(label)
  end

  local function text(s)
    if type(ui.textWrapped) == 'function' then ui.textWrapped(s) else ui.text(s) end
  end

  local function header(s)
    if type(ui.header) == 'function' then ui.header(s) else ui.text(s) end
  end

  panel = function ()
    header('Status')
    text('CSP ' .. C.buildName .. ' (build ' .. tostring(C.build) .. '), drawing via '
      .. (useFullscreen and 'render.fullscreenPass' or 'ui.renderShader'))
    if env.cspChange then text(env.cspChange) end
    if pure then
      text('Pure: ' .. tostring(pure.status)
        .. (pureOn and guard.isBroken('pure') and ' (capture failed on this CSP, so Pure draws directly and Clarity effects are paused)' or ''))
    end
    if guard.cspChanged then text('CSP or Clarity changed since last run: all effects are being re-tested automatically.') end
    for name, why in pairs(C.reason or {}) do text('  ' .. name .. ': ' .. why) end
    if guard.lastCrash then text('Last run crashed while testing "' .. guard.lastCrash .. '"; it has been disabled for this CSP build.') end
    for _, name in ipairs(FEATURES) do
      text('  ' .. name .. ': ' .. tostring(featureState[name] or '...'))
    end
    text(live and live.useLive and 'Using live settings from this panel.' or 'Using Content Manager settings.')
    if button('Use Content Manager settings') then useIniSettings() end
    if button('Re-test all effects') then guard.resetAll() end

    header('Sharpening')
    check('Enabled##sharpen', 'sharpen')
    slider('sharpenStrength', 'Strength', 0, 1, '%.2f')

    header('Debanding')
    check('Enabled##deband', 'deband')
    slider('debandThreshold', 'Threshold', 0.002, 0.04, '%.3f')
    slider('debandRange', 'Range', 4, 32, '%.0f px')
    slider('dither', 'Dither', 0, 2, '%.2f')

    header('Ambient occlusion')
    check('Enabled##ao', 'ao')
    slider('aoStrength', 'Strength', 0, 1, '%.2f')
    slider('aoRadius', 'Radius', 0.1, 2, '%.2f m')
    slider('aoIntensity', 'Intensity', 0.5, 4, '%.2f')
    slider('aoBias', 'Bias', 0, 0.4, '%.2f')
    slider('aoMaxDistance', 'Max distance', 20, 500, '%.0f m')

    header('HDR tonemapping (AgX)')
    text('Replaces the look of your YEBIS PP filter. Turn off if you prefer your current filter colours.')
    check('Enabled##hdr', 'hdr')
    slider('hdrExposure', 'Exposure', -3, 3, '%+.2f EV')
    slider('hdrKey', 'Key', 0.05, 0.5, '%.2f')
    slider('hdrExpMin', 'Min exposure', 0.001, 1, '%.3f')
    slider('hdrExpMax', 'Max exposure', 1, 64, '%.1f')
    slider('hdrAdaptUp', 'Adapt to bright', 0.2, 10, '%.1f')
    slider('hdrAdaptDown', 'Adapt to dark', 0.1, 10, '%.1f')
    slider('hdrContrast', 'Contrast', 0.7, 1.6, '%.2f')
    slider('hdrSaturation', 'Saturation', 0, 2, '%.2f')
    check('Bloom', 'bloom')
    slider('bloomStrength', 'Bloom strength', 0, 0.3, '%.3f')
    slider('bloomThreshold', 'Bloom threshold', 0, 4, '%.2f')

    header('Updates')
    text('Version ' .. tostring(updater.localVersion) .. ': ' .. tostring(updater.status))
    if updater.enabled() then
      if button('Check for updates now') then updater.check(true) end
      if button('Roll back last update') then updater.rollback() end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------

local function dispose()
  disposeCanvas(cv.ao); disposeCanvas(cv.bloom); disposeCanvas(cv.lum)
  disposeCanvas(cv.adaptA); disposeCanvas(cv.adaptB)
  cv = {}
end

return {
  update = update,
  panel = panel,
  dispose = dispose,
  bypass = drawBypass,
}

end
