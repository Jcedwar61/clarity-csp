--[[
  Clarity: capability detection.

  Never checks CSP version numbers to decide what to do. Every feature is enabled
  only if the exact API it needs exists at runtime. That way:
    - older CSP builds simply run fewer effects instead of erroring;
    - newer CSP builds keep working as long as the APIs still exist, and if one is
      removed or renamed, the effect that needs it switches itself off.
]]

local caps = {}

---Safely resolves a dotted path like 'render.fullscreenPass' in the global table.
local function resolve(path)
  local node = _G
  for part in string.gmatch(path, '[^%.]+') do
    if type(node) ~= 'table' and type(node) ~= 'userdata' then return nil end
    local ok, value = pcall(function () return node[part] end)
    if not ok then return nil end
    node = value
  end
  return node
end

local function isFn(path) return type(resolve(path)) == 'function' end
local function exists(path) return resolve(path) ~= nil end

caps.resolve = resolve
caps.isFn = isFn
caps.exists = exists

---CSP build identification. Used only to key the crash guard, never for gating.
function caps.buildCode()
  if isFn('ac.getPatchVersionCode') then
    local ok, v = pcall(ac.getPatchVersionCode)
    -- May come back as a LuaJIT 64-bit integer (cdata) rather than a plain number.
    local n = ok and tonumber(v) or nil
    if n and n > 0 then return n end
  end
  -- Fallback: CSP's own manifest, e.g. SHADERS_PATCH_BUILD=4302.
  if isFn('io.load') and isFn('ac.getFolder') and ac.FolderID and ac.FolderID.ExtRoot then
    local ok, text = pcall(io.load, ac.getFolder(ac.FolderID.ExtRoot) .. '/config/data_manifest.ini')
    if ok and type(text) == 'string' then
      local n = tonumber(text:match('SHADERS_PATCH_BUILD%s*=%s*(%d+)'))
      if n then return n end
    end
  end
  return 0
end

function caps.buildName()
  if isFn('ac.getPatchVersion') then
    local ok, v = pcall(ac.getPatchVersion)
    if ok and v then return tostring(v) end
  end
  return 'unknown'
end

---Enum lookup that tolerates missing tables on old or new builds.
function caps.enum(path, fallback)
  local v = resolve(path)
  if v == nil then return fallback end
  return v
end

---Probes everything once at script start.
function caps.probe()
  local c = {
    isFn = isFn,
    build = caps.buildCode(),
    buildName = caps.buildName(),

    -- Drawing the final image
    fullscreenPass = isFn('render.fullscreenPass'),
    uiRenderShader = isFn('ui.renderShader'),
    drawImage = isFn('ui.drawImage'),
    directPass = isFn('ac.setDirectPass'),
    frameData = isFn('ac.setFrameData'),
    tripleViewport = isFn('ac.isTripleModeActive') and isFn('ac.getTripleScreenViewport'),

    -- Offscreen work
    extraCanvas = isFn('ui.ExtraCanvas'),
    sceneShader = false, -- needs an actual canvas to check, filled below
    canvasShader = false,
    mipsUpdate = false,

    -- Inputs
    subpixelOffset = isFn('ac.getSubpixelOffset'),
    cameraFOV = isFn('ac.getCameraFOV'),

    -- Settings, storage, UI
    scriptSettings = isFn('ac.INIConfig.scriptSettings'),
    storage = isFn('ac.storage'),
    addSettings = isFn('ui.addSettings'),
    slider = isFn('ui.slider'),
    checkbox = isFn('ui.checkbox'),

    -- IO, web (for updater)
    ioLoad = isFn('io.load'),
    ioSave = isFn('io.save'),
    ioMove = isFn('io.move'),
    ioExists = isFn('io.fileExists'),
    ioCreateDir = isFn('io.createDir'),
    webGet = isFn('web.get'),
    sha256 = isFn('ac.checksumSHA256'),
    iniParse = isFn('ac.INIConfig.parse'),
    dirname = isFn('ac.dirname'),
  }

  if c.extraCanvas then
    local ok, probe = pcall(ui.ExtraCanvas, vec2(4, 4), 1)
    if ok and probe then
      c.sceneShader = type(probe.updateSceneWithShader) == 'function'
      c.canvasShader = type(probe.updateWithShader) == 'function'
      c.mipsUpdate = type(probe.mipsUpdate) == 'function'
      if type(probe.dispose) == 'function' then pcall(probe.dispose, probe) end
    end
  end

  c.canDrawFinal = c.fullscreenPass or c.uiRenderShader
  c.reason = {}
  c.tplHash = '0'

  -- What each effect needs. Anything false is reported and switched off.
  c.feature = {
    sharpen = c.canDrawFinal,
    deband = c.canDrawFinal,
    dither = c.canDrawFinal,
    ao = c.canDrawFinal and c.extraCanvas and c.sceneShader,
    hdr = c.canDrawFinal and c.extraCanvas and c.canvasShader and c.mipsUpdate,
    bloom = c.canDrawFinal and c.extraCanvas and c.canvasShader and c.mipsUpdate,
    panel = c.addSettings and c.slider and c.checkbox,
    updater = c.webGet and c.ioSave and c.ioLoad and c.iniParse and c.dirname and c.sha256
      and c.ioMove and c.ioExists and isFn('io.createFileDir') and isFn('io.dirExists'),
  }

  return c
end

--[[
  Reads the shader templates shipped with the *installed* CSP and adapts to them before
  anything compiles. This is the offline half of "update itself when CSP changes": a newer
  or older CSP with different templates is handled immediately, without a crash/retest
  cycle and without a download.
]]
function caps.probeTemplates(c, useFullscreen)
  c.templateBad = false
  if not (c.ioLoad and isFn('ac.getFolder') and ac.FolderID and ac.FolderID.ExtRoot) then return c end
  local root = ac.getFolder(ac.FolderID.ExtRoot) .. '/internal/shader-tpl/'
  local function read(name)
    local ok, s = pcall(io.load, root .. name)
    if ok and type(s) == 'string' and #s > 0 then return s end
    return nil
  end
  local full, uiTpl = read('fullscreen.fx'), read('ui.fx')

  -- Fingerprint, so a template change alone (same build code) still triggers a retest.
  local fp = (full or '') .. '|' .. (uiTpl or '')
  if fp ~= '|' then
    if isFn('ac.checksumXXH') then
      local ok, h = pcall(ac.checksumXXH, fp)
      if ok and h ~= nil then c.tplHash = tostring(h) end
    else
      c.tplHash = tostring(#fp)
    end
  end

  local function has(src, needle) return src == nil or src:find(needle, 1, true) ~= nil end

  -- Final pass template must provide the samplers and PS_IN fields Clarity relies on.
  local finalTpl = useFullscreen and full or uiTpl
  if finalTpl and not (has(finalTpl, 'samLinearClamp') and has(finalTpl, 'samPointClamp') and has(finalTpl, 'PosH')) then
    c.templateBad = true
    for name in pairs(c.feature) do
      if name ~= 'panel' and name ~= 'updater' then
        c.feature[name] = false
        c.reason[name] = 'installed CSP draw template is incompatible'
      end
    end
    return c
  end

  -- AO reconstructs depth with the scene template's linearizeDepth().
  if c.feature.ao and full and not (has(full, 'linearizeDepth') and has(full, 'samPointClamp')) then
    c.feature.ao = false
    c.reason.ao = 'installed CSP scene template has no linearizeDepth()'
  end
  -- HDR/bloom canvases use the UI template, with both samplers (adapt.fx and bloom.fx).
  if uiTpl and not (has(uiTpl, 'samLinearClamp') and has(uiTpl, 'samPointClamp')) then
    c.feature.hdr, c.feature.bloom = false, false
    c.reason.hdr = 'installed CSP canvas template is incompatible'
    c.reason.bloom = c.reason.hdr
  end
  return c
end

return caps
