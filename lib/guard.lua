--[[
  Clarity: crash guard (self-healing across CSP updates).

  When a shader fails to compile, CSP stops the Lua script with a C++ exception,
  and pcall can't catch that. So Clarity keeps a note on disk instead:

    1. Each feature runs on probation, one at a time, the first time it's used
       on a given CSP build. Before it starts, its name is written to `pending`.
    2. After PROBATION_FRAMES clean frames, it's marked verified for this build.
    3. If the script dies mid-probation, `pending` is still set on the next load.
       Quitting the game or changing a setting at that moment looks exactly the same as
       a crash, so the first time only counts as a strike and the feature is tested again.
       The second time in a row, it's marked broken for this build and skipped.
    4. Verdicts are keyed by CSP build + CSP shader templates + Clarity version. When
       any of them changes (CSP upgrade, CSP downgrade, Clarity update or rollback),
       all verdicts reset and every feature is tested again automatically.
]]

local guard = {
  cspDirection = 'same', -- 'first' | 'upgrade' | 'downgrade' | 'same'
  previousBuild = 0,
  previousBuildName = '',
}

local PROBATION_FRAMES = 90
local STALL_FRAMES = 3600 -- about a minute at 60 FPS

local store
local state = { broken = {}, verified = {} }
local probationFrames = 0
local stallFrames = 0
local buildCode = 0

local function resetVerdicts()
  store.pending, store.broken, store.verified, store.strike = '', '', '', ''
  state.broken, state.verified = {}, {}
  probationFrames, stallFrames = 0, 0
end

local function splitSet(s)
  local r = {}
  for item in string.gmatch(s or '', '[^,]+') do r[item] = true end
  return r
end

local function joinSet(t)
  local r = {}
  for k, v in pairs(t) do if v then r[#r + 1] = k end end
  table.sort(r)
  return table.concat(r, ',')
end

local memoryStore = { build = 0, buildName = '', key = '', pending = '', broken = '', verified = '', strike = '' }

---@param key string @Identity of what's being tested: CSP build, template fingerprint, Clarity version.
---@param storeLib table @lib/store.lua (file-backed, survives reloads and crashes).
function guard.init(caps, key, build, buildName, storeLib)
  buildCode = build
  if storeLib then
    local ok, s, persistent = pcall(storeLib.open, 'guard', {
      build = 0,
      buildName = '',
      key = '',
      pending = '',
      broken = '',
      verified = '',
      strike = '',
    })
    if ok and s then
      store = s
      guard.persistent = persistent
    end
  end
  store = store or memoryStore

  -- Which way did CSP move since the last run?
  guard.previousBuild = store.build
  guard.previousBuildName = store.buildName
  if store.build == 0 then
    guard.cspDirection = 'first'
  elseif build > store.build then
    guard.cspDirection = 'upgrade'
  elseif build < store.build then
    guard.cspDirection = 'downgrade'
  else
    guard.cspDirection = 'same'
  end
  store.build = build
  store.buildName = buildName or ''

  if store.key ~= key then
    -- CSP, its templates, or Clarity changed: forget old verdicts, retest everything.
    store.key = key
    resetVerdicts()
    guard.cspChanged = true
  elseif store.pending ~= '' then
    -- Previous run died while this feature was on probation.
    if store.strike == store.pending then
      local b = splitSet(store.broken)
      b[store.pending] = true
      store.broken = joinSet(b)
      guard.lastCrash = store.pending
      store.strike = ''
    else
      store.strike = store.pending
      guard.lastInterrupted = store.pending
    end
    store.pending = ''
  end

  state.broken = splitSet(store.broken)
  state.verified = splitSet(store.verified)
end

function guard.isBroken(name) return state.broken[name] == true end
function guard.isVerified(name) return state.verified[name] == true end
function guard.pending() return store and store.pending or '' end

---Returns true if `name` may run this frame. Call once per frame per wanted feature,
---then call guard.endFrame() after drawing succeeded.
function guard.canRun(name)
  if state.broken[name] then return false end
  if state.verified[name] then return true end
  if store.pending == '' then
    store.pending = name
    probationFrames = 0
    stallFrames = 0
    return true
  end
  return store.pending == name
end

---Call when a feature is no longer wanted (user turned it off) so it doesn't sit in probation.
function guard.release(name)
  if store.pending == name then
    store.pending = ''
    probationFrames = 0
  end
end

---Call at the very end of a frame that completed without errors. `executed` lists the features
---whose shaders actually ran this frame: probation only counts frames where the feature on
---probation really executed (async shader compilation can take a while to finish).
---@param executed table<string, boolean>?
function guard.endFrame(executed)
  if store.pending == '' then return end
  if executed == nil or executed[store.pending] then
    stallFrames = 0
    probationFrames = probationFrames + 1
    if probationFrames >= PROBATION_FRAMES then
      state.verified[store.pending] = true
      if store.strike == store.pending then store.strike = '' end
      store.verified = joinSet(state.verified)
      store.pending = ''
      probationFrames = 0
    end
  else
    -- A feature that never manages to run must not block the rest of the queue.
    stallFrames = stallFrames + 1
    if stallFrames >= STALL_FRAMES then
      stallFrames = 0
      guard.markBroken(store.pending, 'never became ready')
    end
  end
end

---Marks a feature broken right away (for errors that pcall *can* catch).
function guard.markBroken(name, reason)
  state.broken[name] = true
  store.broken = joinSet(state.broken)
  if store.pending == name then store.pending = '' end
  if reason then ac.warn('Clarity: disabled "' .. name .. '" on CSP build ' .. tostring(buildCode) .. ': ' .. tostring(reason)) end
end

function guard.resetAll()
  resetVerdicts()
end

---Called after a live reload of Clarity's core: new code gets tested from scratch.
function guard.rekey(key)
  if store.key ~= key then
    store.key = key
    resetVerdicts()
    guard.cspChanged = true
  end
end

function guard.summary()
  return {
    build = buildCode,
    pending = store.pending,
    broken = store.broken,
    verified = store.verified,
  }
end

return guard
