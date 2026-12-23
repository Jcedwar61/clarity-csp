-- Clarity's tests. Run with: python tools/tests/run_tests.py
return function (host)

local REPO = host.repo
local mock = dofile(REPO .. '/tools/tests/mock.lua')
local failures, count = 0, 0

local function test(name, fn)
  count = count + 1
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then failures = failures + 1 end
  host.out((ok and 'ok    ' or 'FAIL  ') .. name .. (ok and '' or ('\n' .. tostring(err))))
end

local function eq(got, want, what)
  if got ~= want then error((what or 'value') .. ': expected ' .. tostring(want) .. ', got ' .. tostring(got), 2) end
end

local function has(text, needle, what)
  if not tostring(text):find(needle, 1, true) then
    error((what or 'text') .. ': expected to contain "' .. needle .. '", got "' .. tostring(text) .. '"', 2)
  end
end

-- ---------------------------------------------------------------------------
-- Updater
-- ---------------------------------------------------------------------------

local DIR = 'V:/clarity'
local URL = 'https://example.test/update.ini'
local STATE = 'C:/docs/cfg/extension/state/clarity'

local function manifest(version, minB, maxB)
  return '[ABOUT]\nVERSION = ' .. version .. '\n\n[COMPAT]\nMIN_CSP_BUILD = ' .. (minB or 0) .. '\nMAX_CSP_BUILD = ' .. (maxB or 0) .. '\n'
end

local function installLocal(version, minB, maxB)
  mock.fs[DIR .. '/manifest.ini'] = manifest(version, minB, maxB)
  mock.fs[DIR .. '/core/main.lua'] = 'core ' .. version
end

---@param releases {version: string, min: integer?, max: integer?, extra: table<string, string>?}[]
local function publish(releases)
  local out = {}
  for i, r in ipairs(releases) do
    local base = 'https://example.test/' .. r.version .. '/'
    local files = { ['manifest.ini'] = manifest(r.version, r.min, r.max), ['core/main.lua'] = 'core ' .. r.version }
    for k, v in pairs(r.extra or {}) do files[k] = v end
    out[#out + 1] = ('[RELEASE_%d]\nVERSION=%s\nMIN_CSP_BUILD=%d\nMAX_CSP_BUILD=%d\nBASE_URL=%s\n'):format(i - 1, r.version, r.min or 0, r.max or 0, base)
    local names = {}
    for k in pairs(files) do names[#names + 1] = k end
    table.sort(names)
    for j, k in ipairs(names) do
      out[#out + 1] = ('[RELEASE_%d_FILE_%d]\nPATH=%s\nSHA256=%s\n'):format(i - 1, j - 1, k, host.sha256(files[k]))
      mock.remote[base .. k] = files[k]
    end
  end
  mock.remote[URL] = table.concat(out, '\n')
end

---A fresh updater, as after the filter was loaded or reloaded.
local function newUpdater(build)
  local up = dofile(REPO .. '/lib/updater.lua')
  local installed = {}
  up.init({ feature = { updater = true }, isFn = function () return true end }, DIR,
    { updateUrl = URL, updateOnCspChange = true, updateIntervalHours = 24 }, build or 4302,
    function (reason) installed[#installed + 1] = reason end, dofile(REPO .. '/lib/store.lua'))
  return up, installed
end

local function updateTo110()
  installLocal('1.0.0')
  publish({ { version = '1.1.0' } })
  local up, installed = newUpdater()
  up.check(false)
  mock.pump()
  return up, installed
end

test('update: downloads, then waits for a safe moment', function ()
  mock.install(host)
  local up, installed = updateTo110()
  eq(up.waiting(), '1.1.0', 'waiting')
  up.tick(false)
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.0.0', 'file while driving')
  eq(#installed, 0, 'reloads while driving')
  up.tick(true)
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.1.0', 'file after pause')
  eq(up.waiting(), nil, 'waiting after install')
  eq(#installed, 1, 'reloads')
  eq(up.localVersion, '1.1.0', 'version')
  eq(mock.fs[STATE .. '/backup/core/main.lua'], 'core 1.0.0', 'backup')
  eq(up.canRollback(), true, 'can roll back')
end)

test('update: a rolled-back version is not installed again by itself', function ()
  mock.install(host)
  local up = updateTo110()
  up.tick(true)
  eq(up.rollback(), true, 'rollback')
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.0.0', 'file after rollback')
  eq(mock.fs[STATE .. '/backup/core/main.lua'], nil, 'backup removed')
  eq(up.canRollback(), false, 'can roll back twice')

  mock.now = mock.now + 25 * 3600
  local up2 = newUpdater()
  eq(up2.isDue(), true, 'due after a day')
  up2.check(false)
  mock.pump()
  eq(up2.waiting(), nil, 'reinstalled the rolled-back version')
  has(up2.status, 'skipping 1.1.0', 'status')

  up2.check(true) -- "Check for updates now" offers it again
  mock.pump()
  eq(up2.waiting(), '1.1.0', 'offered on request')
end)

test('update: a release newer than the rolled-back one installs', function ()
  mock.install(host)
  local up = updateTo110()
  up.tick(true)
  up.rollback()
  publish({ { version = '1.1.0' }, { version = '1.2.0' } })
  mock.now = mock.now + 25 * 3600
  local up2 = newUpdater()
  up2.check(false)
  mock.pump()
  eq(up2.waiting(), '1.2.0', 'waiting')
end)

test('update: rollback restores only what the last update replaced', function ()
  mock.install(host)
  mock.fs[STATE .. '/backup/shaders/old.fx'] = 'left over from an older update'
  mock.fs[DIR .. '/shaders/old.fx'] = 'current'
  local up = updateTo110()
  up.tick(true)
  up.rollback()
  eq(mock.fs[DIR .. '/shaders/old.fx'], 'current', 'file the update did not touch')
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.0.0', 'file the update replaced')
end)

test('update: rollback also removes files the update added', function ()
  mock.install(host)
  installLocal('1.0.0')
  publish({ { version = '1.1.0', extra = { ['lib/new.lua'] = 'new in 1.1.0' } } })
  local up = newUpdater()
  up.check(false)
  mock.pump()
  up.tick(true)
  eq(mock.fs[DIR .. '/lib/new.lua'], 'new in 1.1.0', 'added file')
  up.rollback()
  eq(mock.fs[DIR .. '/lib/new.lua'], nil, 'added file after rollback')
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.0.0', 'replaced file after rollback')
end)

test('update: no rollback once another version was installed over the update', function ()
  mock.install(host)
  local up = updateTo110()
  up.tick(true)
  eq(up.canRollback(), true, 'right after the update')
  installLocal('1.3.0') -- by hand, or with the setup
  up = newUpdater()
  eq(up.canRollback(), false, 'after installing 1.3.0')
  eq(up.rollback(), false, 'rollback')
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.3.0', 'file')
end)

test('update: a download under way when you roll back does not install afterwards', function ()
  mock.install(host)
  local up = updateTo110()
  up.tick(true)
  publish({ { version = '1.1.0' }, { version = '1.2.0' } })
  up.check(true)   -- the request is on its way...
  up.rollback()    -- ...when the user rolls back
  mock.pump()
  eq(up.waiting(), nil, 'waiting')
  eq(up.busy, false, 'busy')
  has(up.status, 'Rolled back', 'status')
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.0.0', 'file')
end)

test('update: a BASE_URL without the closing slash still downloads', function ()
  mock.install(host)
  installLocal('1.0.0')
  publish({ { version = '1.1.0' } })
  mock.remote[URL] = mock.remote[URL]:gsub('(BASE_URL=[^\n]-)/\n', '%1\n')
  has(mock.remote[URL], 'BASE_URL=https://example.test/1.1.0\n', 'manifest under test')
  local up = newUpdater()
  up.check(false)
  mock.pump()
  eq(up.waiting(), '1.1.0', 'waiting')
end)

test('update: hash mismatch changes nothing and is retried within the hour', function ()
  mock.install(host)
  installLocal('1.0.0')
  publish({ { version = '1.1.0' } })
  mock.remote['https://example.test/1.1.0/core/main.lua'] = 'tampered'
  local up = newUpdater()
  up.check(false)
  mock.pump()
  eq(up.waiting(), nil, 'waiting')
  has(up.status, 'Hash mismatch', 'status')
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.0.0', 'file')
  mock.now = mock.now + 1800
  eq(up.isDue(), false, 'due after 30 min')
  mock.now = mock.now + 1900
  eq(up.isDue(), true, 'due after an hour')
end)

test('update: no retry storm after a successful check', function ()
  mock.install(host)
  installLocal('1.1.0')
  publish({ { version = '1.1.0' } })
  local up = newUpdater()
  up.check(false)
  mock.pump()
  has(up.status, 'Up to date', 'status')
  mock.now = mock.now + 3700
  eq(newUpdater().isDue(), false, 'due after an hour')
  mock.now = mock.now + 24 * 3600
  eq(newUpdater().isDue(), true, 'due after a day')
end)

test('update: a failed write puts the old version back', function ()
  mock.install(host)
  local up, installed = updateTo110()
  mock.failSave = DIR .. '/manifest.ini'
  up.tick(true)
  eq(mock.fs[DIR .. '/core/main.lua'], 'core 1.0.0', 'core')
  eq(mock.fs[DIR .. '/manifest.ini'], manifest('1.0.0'), 'manifest')
  has(up.status, '1.0.0 was restored', 'status')
  eq(up.localVersion, '1.0.0', 'version')
  eq(up.canRollback(), false, 'can roll back')
  eq(#installed, 0, 'reloads')
end)

test('update: a download the session ended on is fetched again next time', function ()
  mock.install(host)
  local up = updateTo110()
  eq(up.waiting(), '1.1.0', 'waiting')
  local up2 = newUpdater() -- new session, minutes later
  eq(up2.waiting(), nil, 'waiting in new session')
  eq(up2.isDue(), true, 'due')
  up2.check(false)
  mock.pump()
  eq(up2.waiting(), '1.1.0', 'waiting again')
end)

test('update: paths outside the filter folder are rejected', function ()
  mock.install(host)
  installLocal('1.0.0')
  publish({ { version = '1.1.0', extra = { ['../evil.lua'] = 'x' } } })
  local up = newUpdater()
  up.check(false)
  mock.pump()
  has(up.status, 'unsafe path', 'status')
  eq(up.waiting(), nil, 'waiting')
end)

test('update: an older CSP gets the newest release that covers it', function ()
  mock.install(host)
  installLocal('1.1.0', 4000, 0)
  publish({ { version = '1.1.0', min = 4000 }, { version = '0.9.0', max = 3999 }, { version = '0.8.0', max = 3999 } })
  local up = newUpdater(3000)
  up.check(false)
  mock.pump()
  eq(up.waiting(), '0.9.0', 'waiting')
  up.tick(true)
  eq(up.localVersion, '0.9.0', 'version')
  eq(newUpdater(3000).localCompatible(), true, 'compatible after switch')
end)

-- ---------------------------------------------------------------------------
-- Crash guard
-- ---------------------------------------------------------------------------

local function newGuard(key)
  local g = dofile(REPO .. '/lib/guard.lua')
  g.init({}, key or 'k1', 4302, '0.3.1', dofile(REPO .. '/lib/store.lua'))
  return g
end

test('guard: one interrupted test is retried, two in a row disable the effect', function ()
  mock.install(host)
  local g = newGuard()
  eq(g.canRun('ao'), true, 'first run')
  g = newGuard() -- the game was closed during the test
  eq(g.isBroken('ao'), false, 'broken after one interruption')
  eq(g.lastInterrupted, 'ao', 'interrupted')
  eq(g.canRun('ao'), true, 'second run')
  g = newGuard()
  eq(g.isBroken('ao'), true, 'broken after two')
  eq(g.lastCrash, 'ao', 'crash')
  eq(g.canRun('ao'), false, 'runs when broken')
end)

test('guard: passing the test clears the strike', function ()
  mock.install(host)
  local g = newGuard()
  g.canRun('ao')
  g = newGuard()
  g.canRun('ao')
  for _ = 1, 90 do g.endFrame({ ao = true }) end
  eq(g.isVerified('ao'), true, 'verified')
  g.resetAll()
  g.canRun('ao')
  g = newGuard()
  eq(g.isBroken('ao'), false, 'broken by an old strike')
end)

test('guard: a new CSP build or Clarity version re-tests everything', function ()
  mock.install(host)
  local g = newGuard()
  g.markBroken('ao')
  eq(newGuard().isBroken('ao'), true, 'kept on the same key')
  eq(newGuard('k2').isBroken('ao'), false, 'kept on a new key')
end)

-- ---------------------------------------------------------------------------
-- The whole filter, run frame by frame against the stand-in API
-- ---------------------------------------------------------------------------

local function runFilter(opts, frames)
  opts = opts or {}
  opts.dir = REPO
  mock.installGame(host, opts)
  dofile(REPO .. '/filter.lua')
  for _ = 1, frames or 700 do
    mock.clock = mock.clock + 1 / 60
    script.update(1 / 60)
  end
  for _, l in ipairs(mock.logs) do
    if l:find('WARN', 1, true) and not opts.expectWarning then error('unexpected warning: ' .. l, 2) end
  end
end

local function openPanel()
  mock.settingsWindow()
  for _, t in ipairs(mock.texts) do
    if tostring(t):find('error', 1, true) then error('panel: ' .. t, 2) end
  end
end

local function pass(valueName)
  for i = #mock.passes, 1, -1 do
    if mock.passes[i].values[valueName] ~= nil then return mock.passes[i] end
  end
  error('no pass uses ' .. valueName, 2)
end

test('filter: default settings run and pass their self-tests', function ()
  runFilter()
  has(mock.fs[STATE .. '/guard.ini'], 'verified=ao,core,deband,sharpen', 'guard state')
  local d = mock.lastFinal.defines
  eq(d.CL_SHARPEN and d.CL_DEBAND and d.CL_AO and d.CL_DITHER, true, 'effects on')
  eq(d.CL_HDR, false, 'HDR')
  eq(mock.lastFinal.values.gSplit, 0, 'split')
  openPanel()
end)

test('filter: HDR and bloom run when enabled', function ()
  runFilter({ settings = { CLARITY_HDR = { ENABLED = true } } }, 1000)
  has(mock.fs[STATE .. '/guard.ini'], 'verified=ao,bloom,core,deband,hdr,sharpen', 'guard state')
  eq(mock.lastFinal.defines.CL_HDR and mock.lastFinal.defines.CL_BLOOM, true, 'HDR and bloom')
  openPanel()
end)

test('filter: out-of-range settings are clamped, unreadable ones use the default', function ()
  runFilter({ settings = { CLARITY_AO = { MAX_DISTANCE = 0, RADIUS = 'abc', INTENSITY = 99 } } })
  local v = pass('gMaxDistance').values
  eq(v.gMaxDistance, 20, 'max distance')
  eq(v.gRadius, 0.6, 'radius')
  eq(v.gIntensity, 4, 'intensity')
end)

test('filter: compare view splits the screen', function ()
  runFilter({ ui = { ['Compare: original on the left'] = true } })
  openPanel()
  script.update(1 / 60)
  eq(mock.lastFinal.values.gSplit, 0.5, 'split')
end)

test('filter: reset to defaults overrides Content Manager settings and is remembered', function ()
  runFilter({ settings = { CLARITY_SHARPEN = { STRENGTH = 0.9 } }, ui = { ['Reset to defaults'] = true } })
  eq(mock.lastFinal.values.gSharpen, 0.9, 'before')
  openPanel()
  script.update(1 / 60)
  eq(mock.lastFinal.values.gSharpen, 0.45, 'after')
  has(mock.fs[STATE .. '/live.ini'], 'useLive=1', 'live settings')
  has(mock.fs[STATE .. '/live.ini'], 'sharpenStrength=0.45', 'live settings')
end)

test('filter: a moved slider is saved once it rests, not every frame', function ()
  runFilter({ slide = { ['##sharpenStrength'] = 0.8 } })
  openPanel()
  script.update(1 / 60)
  eq(mock.lastFinal.values.gSharpen, 0.8, 'applied at once')
  eq(mock.fs[STATE .. '/live.ini'], nil, 'saved while moving')
  mock.clock = mock.clock + 0.5
  script.update(1 / 60)
  has(mock.fs[STATE .. '/live.ini'], 'sharpenStrength=0.8', 'saved after resting')
end)

test('filter: settings edited in Content Manager replace older ones from the panel', function ()
  local cm = { CLARITY_SHARPEN = { STRENGTH = 0.9 } }
  runFilter({ settings = cm, ui = { ['Reset to defaults'] = true } })
  openPanel()
  runFilter({ settings = cm, keepFiles = true })
  eq(mock.lastFinal.values.gSharpen, 0.45, 'panel settings kept while Content Manager is unchanged')
  runFilter({ settings = { CLARITY_SHARPEN = { STRENGTH = 0.7 } }, keepFiles = true })
  eq(mock.lastFinal.values.gSharpen, 0.7, 'Content Manager edit applied')
  has(mock.fs[STATE .. '/live.ini'], 'useLive=0', 'live settings')
  openPanel()
end)

test('filter: an empty HDR buffer turns HDR off, but only while driving', function ()
  local hdr = { CLARITY_HDR = { ENABLED = true } }
  runFilter({ settings = hdr, hdrEmpty = true, expectWarning = true }, 1500)
  has(mock.fs[STATE .. '/guard.ini'], 'broken=hdr', 'driving')
  eq(mock.lastFinal.defines.CL_HDR, false, 'HDR after the check')

  mock.installGame(host, { dir = REPO, settings = hdr, hdrEmpty = true })
  mock.sim.isPaused = true
  dofile(REPO .. '/filter.lua')
  for _ = 1, 1500 do
    mock.clock = mock.clock + 1 / 60
    script.update(1 / 60)
  end
  has(mock.fs[STATE .. '/guard.ini'], 'broken=\n', 'paused on a black screen')
end)

test('filter: bloom does not wait in the self-test queue for an HDR that is disabled', function ()
  local hdr = { CLARITY_HDR = { ENABLED = true } }
  runFilter({ settings = hdr }, 60)
  -- As after HDR failed its own test: disabled, and bloom never tested.
  local g = mock.fs[STATE .. '/guard.ini']
  g = g:gsub('broken=[^\n]*', 'broken=hdr'):gsub('verified=[^\n]*', 'verified=core'):gsub('pending=[^\n]*', 'pending=')
  mock.fs[STATE .. '/guard.ini'] = g
  runFilter({ settings = hdr, keepFiles = true }, 4500)
  g = mock.fs[STATE .. '/guard.ini']
  has(g, 'broken=hdr\n', 'only HDR disabled')
  has(g, 'pending=\n', 'nothing left on probation')
  has(g, 'sharpen', 'the other effects got their test')
end)

test('filter: the previous look stays while a new combination of effects compiles', function ()
  local function step(n)
    for _ = 1, n do
      mock.clock = mock.clock + 1 / 60
      script.update(1 / 60)
    end
  end
  runFilter({ compileFrames = 20, ui = { ['Enabled##sharpen'] = true } }, 1500)
  eq(mock.lastFinal.defines.CL_SHARPEN, true, 'sharpen before')
  openPanel() -- sharpening is switched off
  step(5)
  eq(mock.lastFinal.defines ~= nil and mock.lastFinal.defines.CL_SHARPEN, true, 'look while compiling')
  step(40)
  eq(mock.lastFinal.defines ~= nil and mock.lastFinal.defines.CL_SHARPEN, false, 'look once compiled')

  -- Same when an effect with its own canvas goes away. (AO alone going off needs no compile: that
  -- combination already ran while the effects came on one by one. AO and sharpening off is new.)
  runFilter({ compileFrames = 20, ui = { ['Enabled##ao'] = true, ['Enabled##sharpen'] = true } }, 1500)
  openPanel()
  step(5)
  eq(mock.lastFinal.defines ~= nil and mock.lastFinal.defines.CL_AO, true, 'AO look while compiling')
  step(40)
  eq(mock.lastFinal.defines ~= nil and mock.lastFinal.defines.CL_AO, false, 'AO look once compiled')
end)

host.out(('%d tests, %d failed'):format(count, failures))
return failures

end
