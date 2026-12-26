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
}

-- Allowed range of every numeric setting: used by the panel sliders, and to keep a hand-edited
-- or outdated settings file from feeding the shaders values they can't handle.
local RANGES = {
  sharpenStrength = { 0, 1 },
  debandThreshold = { 0.002, 0.04 }, debandRange = { 4, 32 }, dither = { 0, 2 },
  aoStrength = { 0, 1 }, aoRadius = { 0.1, 2 }, aoIntensity = { 0.5, 4 }, aoBias = { 0, 0.4 }, aoMaxDistance = { 20, 500 },
  hdrExposure = { -3, 3 }, hdrKey = { 0.05, 0.5 }, hdrExpMin = { 0.001, 1 }, hdrExpMax = { 1, 64 },
  hdrAdaptUp = { 0.2, 10 }, hdrAdaptDown = { 0.1, 10 }, hdrContrast = { 0.7, 1.6 }, hdrSaturation = { 0, 2 },
  bloomStrength = { 0, 0.3 }, bloomThreshold = { 0, 4 },
}

local function sanitize(c)
  for k, r in pairs(RANGES) do
    local v = tonumber(c[k])
    if not v or v ~= v then v = DEFAULTS[k] end
    c[k] = math.max(r[1], math.min(r[2], v))
  end
  return c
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
  return c
end

local iniCfg = sanitize(readIni())

-- Fingerprint of the Content Manager settings, to notice when they were edited there.
local function stampOf(c)
  local keys = {}
  for k in pairs(DEFAULTS) do keys[#keys + 1] = k end
  table.sort(keys)
  local h = 5381
  for _, k in ipairs(keys) do
    local s = k .. '=' .. tostring(c[k]) .. ';'
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 2147483647 end
  end
  return h
end
local iniStamp = stampOf(iniCfg)
local cmChanged = false -- Content Manager settings were edited after the panel's: they win
local cfg = copyTable(iniCfg)

local live
if env.store then
  -- File-backed store outside the folders CSP watches (ac.storage might be saved next to the
  -- filter's settings file, and any change there makes CSP reload the filter).
  local layout = { useLive = false, iniStamp = 0 }
  for k in pairs(DEFAULTS) do layout[k] = iniCfg[k] end
  local ok, s = pcall(env.store.open, 'live', layout)
  if ok and s then live = s end
end
if live and live.useLive then
  -- Settings changed in Content Manager after the last change in the panel replace the panel's:
  -- otherwise editing them there would silently do nothing.
  if live.iniStamp == 0 then
    live.iniStamp = iniStamp
  elseif live.iniStamp ~= iniStamp then
    live.useLive = false
    cmChanged = true
  end
end
if live and live.useLive then
  for k in pairs(DEFAULTS) do
    if live[k] ~= nil then cfg[k] = live[k] end
  end
  sanitize(cfg)
end

local sessionLive = false -- panel settings are in use (also when they can't be saved)
local function markLive()
  sessionLive, cmChanged = true, false
  if not live then return end
  live.useLive = true
  live.iniStamp = iniStamp
  for k in pairs(DEFAULTS) do live[k] = cfg[k] end
end

-- A slider being dragged changes every frame: save once it has been still for a moment.
local liveDirtyAt
local function touchLive() liveDirtyAt = os.clock() end
local function flushLive(now)
  if liveDirtyAt and (now or os.clock() - liveDirtyAt > 0.3) then
    liveDirtyAt = nil
    markLive()
  end
end

local function useIniSettings()
  liveDirtyAt, cmChanged, sessionLive = nil, false, false
  if live then live.useLive = false end
  cfg = copyTable(iniCfg)
end

local function useDefaults()
  for k in pairs(DEFAULTS) do cfg[k] = DEFAULTS[k] end
  markLive()
end

local compare = false -- before/after split view; a panel toggle, never saved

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

local idleFrames = { ao = 0, bloom = 0, hdr = 0 }
local KEEP_FRAMES = 120

---True once a canvas has gone unused for KEEP_FRAMES frames in a row.
local function unused(name, wanted, canvas)
  if wanted or not canvas then
    idleFrames[name] = 0
    return false
  end
  idleFrames[name] = idleFrames[name] + 1
  return idleFrames[name] > KEEP_FRAMES
end

local function ensureCanvases(size, wantAO, wantHDR, wantBloom)
  local w, h = math.max(1, math.floor(size.x)), math.max(1, math.floor(size.y))
  if w ~= res.w or h ~= res.h then
    disposeCanvas(cv.ao); disposeCanvas(cv.bloom)
    cv.ao, cv.bloom = nil, nil
    ready.ao, ready.bloom = false, false
    res.w, res.h = w, h
  end
  local function half() return vec2(math.max(1, math.floor(w / 2)), math.max(1, math.floor(h / 2))) end
  if wantAO and not cv.ao then
    cv.ao = newCanvas(half(), 1, FMT_RG16F)
    if cv.ao then pcall(cv.ao.clear, cv.ao, rgbm(1, 1000, 0, 1)) end
  end
  if wantHDR and not cv.lum then
    cv.lum = newCanvas(vec2(128, 128), 8, FMT_RG16F)
    cv.adaptA = newCanvas(vec2(1, 1), 1, FMT_R32F)
    cv.adaptB = newCanvas(vec2(1, 1), 1, FMT_R32F)
    ready.lum, ready.adapt = false, 0
  end
  if wantBloom and not cv.bloom then
    cv.bloom = newCanvas(half(), 6, FMT_RGBA16F)
    ready.bloom = false
  end
  -- Free memory for features that got switched off, after a moment: the final pass keeps using
  -- them while the shader for the new combination of effects compiles (see lastGood).
  if unused('ao', wantAO, cv.ao) then disposeCanvas(cv.ao); cv.ao = nil; ready.ao = false end
  if unused('bloom', wantBloom, cv.bloom) then disposeCanvas(cv.bloom); cv.bloom = nil; ready.bloom = false end
  if unused('hdr', wantHDR, cv.lum) then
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
local function checkHdrSignal(sim)
  if not FMT_R32F or hdrProbe.busy or ready.adapt < 10 then return end
  -- Loading screens, menus and fades are black too: only judge the picture while driving.
  if sim.isPaused or sim.isInMainMenu or sim.isReplayActive then
    hdrProbe.emptyHits = 0
    return
  end
  local now = os.clock()
  if now - hdrProbe.lastCheck < 2 then return end
  hdrProbe.lastCheck = now
  local c = currentAdapt()
  if not c or type(c.accessData) ~= 'function' then return end
  hdrProbe.busy = true
  local started = pcall(c.accessData, c, function (err, data)
    hdrProbe.busy = false
    if err or not data then return end
    local ok, value = pcall(data.floatValue, data, 0, 0)
    pcall(data.dispose, data)
    if not ok or type(value) ~= 'number' then return end
    if value <= -9.19 then -- every pixel at the floor of lum.fx, log(1e-4): no data at all
      hdrProbe.emptyHits = hdrProbe.emptyHits + 1
      if hdrProbe.emptyHits >= 5 then -- 10 s without a single lit pixel
        hdrProbe.emptyHits = 0 -- a re-test gets the full 10 s again
        guard.markBroken('hdr', 'dynamic::hdr returned an empty image on this build')
      end
    else
      hdrProbe.emptyHits = 0
    end
  end)
  if not started then hdrProbe.busy = false end
end

local finalCache = {}

---The final pass for a combination of effects. Runs every frame, so only a new combination allocates.
local function finalParamsFor(hdr, bloom, ao, sharpen, deband, dither)
  local key = (hdr and 1 or 0) + (bloom and 2 or 0) + (ao and 4 or 0) + (sharpen and 8 or 0) + (deband and 16 or 0) + (dither and 32 or 0)
  local p = finalCache[key]
  if p then return p end
  local defs = { CL_HDR = hdr, CL_BLOOM = bloom, CL_AO = ao, CL_SHARPEN = sharpen, CL_DEBAND = deband, CL_DITHER = dither }
  p = {
    async = true,
    blendMode = BLEND_OPAQUE,
    depthMode = DEPTH_OFF,
    defines = defs,
    textures = { txInput = 'dynamic::screen', txHdr = false, txAdapt = false, txBloom = false, txAO = false },
    values = {
      gTexel = vec2(0, 0), gAOTexel = vec2(0, 0), gFrame = 0, gSplit = 0,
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

local lastGood -- the final-pass variant that drew last

---Points a final-pass variant at the current canvases and settings.
---Returns false if it needs a canvas that is gone or not filled yet.
local function fillFinal(p, input, size)
  local d = p.defines
  if (d.CL_HDR and guard.isBroken('hdr')) or (d.CL_BLOOM and guard.isBroken('bloom'))
    or (d.CL_AO and guard.isBroken('ao')) or (d.CL_SHARPEN and guard.isBroken('sharpen'))
    or (d.CL_DEBAND and guard.isBroken('deband')) then return false end
  if d.CL_HDR and not (cv.adaptA and cv.adaptB and ready.adapt >= 2) then return false end
  if d.CL_BLOOM and not (cv.bloom and ready.bloom) then return false end
  if d.CL_AO and not (cv.ao and ready.ao) then return false end
  local t, v = p.textures, p.values
  t.txInput = input
  t.txHdr = d.CL_HDR and 'dynamic::hdr' or false
  t.txAdapt = d.CL_HDR and currentAdapt() or false
  t.txBloom = d.CL_BLOOM and cv.bloom or false
  t.txAO = d.CL_AO and cv.ao or false
  v.gTexel = vec2(1 / math.max(1, size.x), 1 / math.max(1, size.y))
  v.gAOTexel = vec2(2 / math.max(1, size.x), 2 / math.max(1, size.y))
  v.gFrame = frame % 1024
  v.gSplit = compare and 0.5 or 0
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
  return true
end

-- Alpha is forced to 1: Pure's own pass-through writes 0 into the capture this may copy.
local bypassParams = {
  blendMode = BLEND_OPAQUE,
  depthMode = DEPTH_OFF,
  textures = { txInput = 'dynamic::screen' },
  shader = 'float4 main(PS_IN pin) { return float4(txInput.SampleLevel(samLinearClamp, pin.Tex, 0).rgb, 1); }',
}
if not useFullscreen then
  bypassParams.p1 = vec2(0, 0)
  bypassParams.p2 = vec2(1, 1)
  bypassParams.depthMode = nil
end

local function drawPass(p, size)
  if useFullscreen then return render.fullscreenPass(p) end
  p.p2 = vec2(size.x, size.y)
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
    if not C.feature.hdr or guard.isBroken('hdr') then return false, 'needs HDR, which is not running' end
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

local coreErrors, pureErrors = 0, 0

---Pure's own image if it's hosted, otherwise (or if Pure fails too) the untouched one.
local function drawWithoutClarity(dt, size)
  if not (pureOn and pure.drawDirect(dt)) then drawBypass(size) end
end

local function update(dt)
  frame = frame + 1
  flushLive()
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
    drawWithoutClarity(dt, size)
    return
  end

  -- Pure capture failed on this CSP build: Pure draws itself, Clarity stays out of the way.
  if pureOn and guard.isBroken('pure') then
    drawWithoutClarity(dt, size)
    return
  end

  local active = decide(sim, triple)

  local input = 'dynamic::screen'
  if pureOn then
    if not active.pure then
      drawWithoutClarity(dt, size)
      return
    end
    local okPure, captured = pcall(pure.render, dt, size)
    if not okPure or not captured then
      -- As with the core below: once it has passed its self-test, only an error that persists counts.
      pureErrors = pureErrors + 1
      if pureErrors >= 30 or not guard.isVerified('pure') then
        pureErrors = 0
        guard.markBroken('pure', captured)
      end
      drawWithoutClarity(dt, size)
      return
    end
    pureErrors = 0
    input = captured
  end

  ensureCanvases(size, active.ao, active.hdr, active.bloom)

  if active.ao and cv.ao then runFeature('ao', runAO, sim, size) end
  if active.hdr and cv.lum and cv.adaptA and cv.adaptB then
    if runFeature('hdr', runHDR, dt) then checkHdrSignal(sim) end
  end
  if active.bloom and cv.bloom and ready.adapt >= 2 then runFeature('bloom', runBloom, size) end

  -- Until the final pass itself has passed its self-test, just copy the (possibly Pure) image.
  if not active.core then
    drawBypass(size, input)
    guard.endFrame({ pure = pureOn })
    return
  end

  -- An effect whose pass failed just now is out of this frame's final pass already.
  local hdrOn = active.hdr == true and ready.adapt >= 2 and not guard.isBroken('hdr')
  local p = finalParamsFor(
    hdrOn,
    hdrOn and active.bloom == true and ready.bloom and not guard.isBroken('bloom'),
    active.ao == true and ready.ao and cv.ao ~= nil and not guard.isBroken('ao'),
    active.sharpen == true,
    active.deband == true,
    active.deband == true and cfg.dither > 0)
  fillFinal(p, input, size)
  local drawn = p
  local ok, result = pcall(drawPass, p, size)
  if ok and result == false and lastGood and lastGood ~= p and fillFinal(lastGood, input, size) then
    -- The shader for this combination of effects is still compiling: keep the previous look
    -- meanwhile, instead of flashing the unprocessed image.
    drawn = lastGood
    ok, result = pcall(drawPass, lastGood, size)
    if not ok then
      lastGood, ok, result = nil, true, false
    end
  end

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
    lastGood = drawn
    local d = drawn.defines
    executed.pure = pureOn
    executed.core = true
    executed.sharpen = d.CL_SHARPEN
    executed.deband = d.CL_DEBAND
    executed.ao = d.CL_AO
    executed.hdr = d.CL_HDR
    executed.bloom = d.CL_BLOOM
  end

  guard.endFrame(executed)
end

-- ---------------------------------------------------------------------------
-- In-game settings panel contents (the window itself is registered once by filter.lua)
-- ---------------------------------------------------------------------------

local panel

if C.feature.panel then
  local canTip = type(ui.itemHovered) == 'function' and type(ui.setTooltip) == 'function'

  local function tip(s)
    if s and canTip and ui.itemHovered() then ui.setTooltip(s) end
  end

  local function check(label, key, help)
    if ui.checkbox(label, cfg[key]) then
      cfg[key] = not cfg[key]
      touchLive()
    end
    tip(help)
  end

  local function slider(key, label, fmt, help)
    local r = RANGES[key]
    local value, changed = ui.slider('##' .. key, cfg[key], r[1], r[2], label .. ': ' .. fmt)
    if changed then
      cfg[key] = math.max(r[1], math.min(r[2], value)) -- Ctrl+click lets any number be typed
      touchLive()
    end
    tip(help and (help .. '\nCtrl+click to type a value.') or 'Ctrl+click to type a value.')
  end

  local function button(label, help)
    local pressed = type(ui.button) == 'function' and ui.button(label)
    tip(help)
    return pressed
  end

  local function sameLine()
    if type(ui.sameLine) == 'function' then ui.sameLine(0, 8) end
  end

  local function text(s)
    if type(ui.textWrapped) == 'function' then ui.textWrapped(s) else ui.text(s) end
  end

  local function header(s)
    if type(ui.header) == 'function' then ui.header(s) else ui.text(s) end
  end

  panel = function ()
    flushLive()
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
    if guard.lastCrash then text('"' .. guard.lastCrash .. '" stopped the filter twice in a row while being tested; it has been disabled for this CSP build.') end
    if guard.lastInterrupted then text('The last run ended while "' .. guard.lastInterrupted .. '" was being tested; testing it once more.') end
    for _, name in ipairs(FEATURES) do
      text('  ' .. name .. ': ' .. tostring(featureState[name] or '...'))
    end

    if ui.checkbox('Compare: original on the left', compare) then compare = not compare end
    tip('Splits the screen: left half without Clarity, right half with it. Not saved.')
    if button('Re-test all effects', 'Forgets the self-test results for this CSP build, including disabled effects, and tests everything again.') then
      guard.resetAll()
    end

    header('Settings')
    local usingLive = liveDirtyAt ~= nil or sessionLive or (live ~= nil and live.useLive)
    text(usingLive and 'Using the settings from this window.' or 'Using Content Manager settings.')
    if cmChanged then text('The settings were changed in Content Manager, so those replaced the ones made in this window.') end
    if usingLive then
      if button('Use Content Manager settings', 'Drops the changes made in this window.') then useIniSettings() end
      if live then sameLine() end
    end
    if live then
      if button('Reset to defaults', 'Sets every effect to the values Clarity ships with.') then useDefaults() end
    end

    header('Sharpening')
    check('Enabled##sharpen', 'sharpen', 'Restores detail lost to TAA, DLSS or FSR.')
    if cfg.sharpen then slider('sharpenStrength', 'Strength', '%.2f') end

    header('Debanding')
    check('Enabled##deband', 'deband', 'Smooths colour steps in skies, fog and dark gradients.')
    if cfg.deband then
      slider('debandThreshold', 'Threshold', '%.3f', 'How different neighbouring pixels may be and still count as banding. Too high blurs fine detail.')
      slider('debandRange', 'Range', '%.0f px', 'How far to look for the other side of a band.')
      slider('dither', 'Dither', '%.2f', 'Fine noise that hides the remaining steps. 0 turns it off.')
    end

    header('Ambient occlusion')
    check('Enabled##ao', 'ao', 'Contact shadows from the depth buffer. Not used in VR, triple screens or custom video modes.')
    if cfg.ao then
      slider('aoStrength', 'Strength', '%.2f')
      slider('aoRadius', 'Radius', '%.2f m', 'How far from a surface shadows reach.')
      slider('aoIntensity', 'Intensity', '%.2f')
      slider('aoBias', 'Bias', '%.2f', 'Raise if flat surfaces look dirty.')
      slider('aoMaxDistance', 'Max distance', '%.0f m', 'AO fades out towards this distance.')
    end

    header('HDR tonemapping (AgX)')
    if pureOn then
      text('Off while Clarity hosts Pure: Pure does its own tonemapping and eye adaptation.')
    else
      text('Replaces the look of your YEBIS PP filter. Turn off if you prefer your current filter colours.')
      check('Enabled##hdr', 'hdr')
      if cfg.hdr then
        slider('hdrExposure', 'Exposure', '%+.2f EV')
        slider('hdrKey', 'Key', '%.2f', 'The brightness the average scene is exposed to.')
        slider('hdrExpMin', 'Min exposure', '%.3f', 'Limit for very bright scenes.')
        slider('hdrExpMax', 'Max exposure', '%.1f', 'Limit for very dark scenes.')
        slider('hdrAdaptUp', 'Adapt to bright', '%.1f', 'Higher is faster.')
        slider('hdrAdaptDown', 'Adapt to dark', '%.1f', 'Higher is faster.')
        slider('hdrContrast', 'Contrast', '%.2f')
        slider('hdrSaturation', 'Saturation', '%.2f')
        check('Bloom', 'bloom')
        if cfg.bloom then
          slider('bloomStrength', 'Bloom strength', '%.3f')
          slider('bloomThreshold', 'Bloom threshold', '%.2f', 'Only areas brighter than this glow.')
        end
      end
    end

    header('Updates')
    text('Version ' .. tostring(updater.localVersion) .. ': ' .. tostring(updater.status))
    if updater.enabled() then
      local waiting = type(updater.waiting) == 'function' and updater.waiting()
      if waiting then
        if button('Install ' .. waiting .. ' now', 'The image may flicker for a moment while the filter reloads.') then updater.applyNow() end
      elseif not updater.busy then
        if button('Check for updates now', 'Also offers a version you rolled back before.') then updater.check(true) end
      end
      if type(updater.canRollback) == 'function' and updater.canRollback() then
        if waiting or not updater.busy then sameLine() end
        if button('Roll back last update', 'Restores the previous version. The version removed is not installed again on this CSP build unless you check for updates here.') then
          updater.rollback()
        end
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------

local function dispose()
  flushLive(true)
  disposeCanvas(cv.ao); disposeCanvas(cv.bloom); disposeCanvas(cv.lum)
  disposeCanvas(cv.adaptA); disposeCanvas(cv.adaptB)
  cv = {}
end

return {
  update = update,
  panel = panel,
  dispose = dispose,
  flush = function () flushLive(true) end, -- before a newer core takes over
  bypass = drawBypass,
}

end
