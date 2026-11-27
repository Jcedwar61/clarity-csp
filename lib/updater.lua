--[[
  Clarity: self-updater that follows the installed CSP version.

  When a different CSP build is detected at load (newer OR older), the updater checks
  right away and installs the release built for that CSP build:
    - newer CSP  -> newest Clarity release whose CSP range covers it (usually an upgrade);
    - older CSP  -> if the installed Clarity release doesn't cover that build, it installs
                    the newest one that does, even if it's an older version (downgrade).
  The new code is then hot-reloaded in the same session (see filter.lua), and rolled
  back automatically if it fails to load.

  Without a manifest URL nothing is downloaded. Clarity still adapts on its own:
  API detection, template checks and per-build self-tests (lib/caps.lua, lib/guard.lua).

  Safety rules:
    - HTTPS only; every file needs a SHA-256 hash and is verified before anything is written;
    - only files inside this filter's folder with whitelisted extensions are written;
    - everything is staged first and moved into place only when all files are verified;
    - replaced files go to `.backup/` and can be restored with `updater.rollback()`.

  Manifest format (INI), any number of releases:

    [RELEASE_0]
    VERSION=1.1.0
    MIN_CSP_BUILD=0        ; 0 = no lower bound
    MAX_CSP_BUILD=0        ; 0 = no upper bound
    BASE_URL=https://example.com/clarity/1.1.0/

    [RELEASE_0_FILE_0]
    PATH=core/main.lua
    SHA256=<64 hex chars>
]]

local updater = {
  status = 'Disabled (no update URL set)',
  busy = false,
  localVersion = '0',
}

local ALLOWED_EXT = { lua = true, fx = true, ini = true, md = true, txt = true, png = true }

local caps, dir, store, cfg, buildCode, onInstalled
local localMin, localMax = 0, 0

local function parseVersion(v)
  local r = {}
  for n in string.gmatch(tostring(v or '0'), '%d+') do r[#r + 1] = tonumber(n) end
  return r
end

local function compareVersions(a, b)
  local va, vb = parseVersion(a), parseVersion(b)
  for i = 1, math.max(#va, #vb) do
    local x, y = va[i] or 0, vb[i] or 0
    if x ~= y then return x > y and 1 or -1 end
  end
  return 0
end

local function inRange(build, minB, maxB)
  return (minB == 0 or build >= minB) and (maxB == 0 or build <= maxB)
end

local function toHex(s)
  return (s:gsub('.', function (ch) return string.format('%02x', string.byte(ch)) end))
end

local function sha256Hex(data)
  local ok, h = pcall(ac.checksumSHA256, data)
  if not ok or type(h) ~= 'string' then return nil end
  if #h == 64 then return h:lower() end
  if #h == 32 then return toHex(h) end
  return h:lower()
end

local function safeRelPath(p)
  if type(p) ~= 'string' or p == '' then return nil end
  p = p:gsub('\\', '/')
  if p:find('%.%.') or p:find(':') or p:sub(1, 1) == '/' or p:find('^%.') then return nil end
  local ext = p:match('%.([%w]+)$')
  if not ext or not ALLOWED_EXT[ext:lower()] then return nil end
  return p
end

local function join(a, b) return a .. '/' .. b end

local finish

---Wraps an async callback so an error inside it can never take the filter down.
local function safe(fn)
  return function (...)
    local ok, err = pcall(fn, ...)
    if not ok then finish('Updater error: ' .. tostring(err)) end
  end
end

local stateRoot -- outside every folder CSP watches (see lib/store.lua)

---Reads `KEY = value` from manifest text with plain patterns (no INI parser quirks).
local function manifestValue(text, key)
  local v = ('\n' .. text):match('\n%s*' .. key .. '%s*=%s*([^\r\n;]*)')
  return v and v:match('^%s*(.-)%s*$') or nil
end

function updater.readVersion(folder)
  local ok, text = pcall(io.load, join(folder, 'manifest.ini'))
  if not ok or type(text) ~= 'string' then return '0', 0, 0 end
  return manifestValue(text, 'VERSION') or '0',
    tonumber(manifestValue(text, 'MIN_CSP_BUILD') or '0') or 0,
    tonumber(manifestValue(text, 'MAX_CSP_BUILD') or '0') or 0
end

local function readLocalManifest()
  updater.localVersion, localMin, localMax = updater.readVersion(dir)
  -- A release installed by the updater records its real CSP range here.
  if store and store.installedVersion == updater.localVersion then
    localMin, localMax = store.installedMin, store.installedMax
  end
end

---@param settings {updateUrl: string, updateOnCspChange: boolean, updateIntervalHours: number}
---@param installedCallback fun(reason: string) @Called after files were replaced, to hot-reload.
---@param storeLib table @lib/store.lua
function updater.init(capsTable, scriptDir, settings, build, installedCallback, storeLib)
  caps, dir, cfg, buildCode, onInstalled = capsTable, scriptDir, settings, build, installedCallback
  local persistent = false
  if storeLib then
    local ok, s, p = pcall(storeLib.open, 'updater', {
      lastCheck = 0, lastBuild = 0, lastResult = '', backupVersion = '',
      installedVersion = '', installedMin = 0, installedMax = 0,
    })
    if ok and s then store, persistent = s, p end
    stateRoot = storeLib.root()
  end
  store = store or { lastCheck = 0, lastBuild = 0, lastResult = '', backupVersion = '',
    installedVersion = '', installedMin = 0, installedMax = 0 }
  -- Without persistent state a reload could re-trigger a check forever: refuse to run.
  updater.safe = persistent and stateRoot ~= nil

  readLocalManifest()
  updater.cspChanged = store.lastBuild ~= 0 and store.lastBuild ~= build

  if not caps.feature.updater then
    updater.status = 'Unavailable on this CSP build (needs web + IO APIs)'
  elseif not updater.safe then
    updater.status = 'Unavailable: cannot keep updater state outside the filter folder'
  elseif not cfg.updateUrl or cfg.updateUrl == '' then
    updater.status = 'Not configured: set an update URL to receive releases for other CSP versions'
  elseif not cfg.updateUrl:lower():find('^https://') then
    updater.status = 'Disabled: update URL must start with https://'
  else
    updater.status = store.lastResult ~= '' and store.lastResult or 'Idle'
  end
end

function updater.enabled()
  return caps ~= nil and caps.feature.updater == true and updater.safe == true and type(cfg.updateUrl) == 'string'
    and cfg.updateUrl:lower():find('^https://') ~= nil
end

---True if the installed Clarity release declares support for the running CSP build.
function updater.localCompatible()
  return inRange(buildCode, localMin, localMax)
end

local MIN_SECONDS_BETWEEN_CHECKS = 600

function updater.isDue()
  if not updater.enabled() or updater.busy then return false end
  local sinceLast = os.time() - (store.lastCheck or 0)
  if store.lastBuild ~= buildCode and (cfg.updateOnCspChange ~= false or not updater.localCompatible()) then
    -- A CSP change is checked once, right away (lastBuild is recorded when the check starts).
    return true
  end
  if sinceLast < MIN_SECONDS_BETWEEN_CHECKS then return false end
  return sinceLast > (cfg.updateIntervalHours or 24) * 3600
end

function finish(msg)
  updater.busy = false
  updater.status = msg
  store.lastResult = msg
  store.lastCheck = os.time()
  store.lastBuild = buildCode
  ac.log('Clarity updater: ' .. msg)
end

local function pickRelease(ini)
  local best
  for i = 0, 63 do
    local sec = 'RELEASE_' .. i
    local version = tostring(ini:get(sec, 'VERSION', ''))
    if version == '' then break end
    local minB = tonumber(ini:get(sec, 'MIN_CSP_BUILD', 0)) or 0
    local maxB = tonumber(ini:get(sec, 'MAX_CSP_BUILD', 0)) or 0
    if inRange(buildCode, minB, maxB) and (not best or compareVersions(version, best.version) > 0) then
      local files = {}
      for j = 0, 255 do
        local fsec = sec .. '_FILE_' .. j
        local path = tostring(ini:get(fsec, 'PATH', ''))
        if path == '' then break end
        files[#files + 1] = { path = path, sha = tostring(ini:get(fsec, 'SHA256', '')):lower() }
      end
      best = { version = version, minB = minB, maxB = maxB, base = tostring(ini:get(sec, 'BASE_URL', '')), files = files }
    end
  end
  return best
end

local function install(release, why)
  if not release.base:lower():find('^https://') then return finish('Rejected: BASE_URL is not HTTPS') end
  if #release.files == 0 then return finish('Rejected: release has no files') end
  for _, f in ipairs(release.files) do
    f.rel = safeRelPath(f.path)
    if not f.rel then return finish('Rejected: unsafe path "' .. tostring(f.path) .. '"') end
    if #f.sha ~= 64 then return finish('Rejected: missing SHA-256 for ' .. f.rel) end
  end

  -- Downloads are verified and kept in memory (files are small). Nothing is written inside
  -- the filter folder until every file is ready, because CSP reloads the filter on any change
  -- there. Then all files are written in one synchronous step, so a reload can't land mid-way.
  local staged = {}
  local index = 0
  local function nextFile()
    index = index + 1
    local f = release.files[index]
    if not f then
      local fromVersion = updater.localVersion
      local backupRoot = join(stateRoot, 'backup')
      -- Record the outcome first: the reload CSP triggers after the writes must find it.
      store.backupVersion = fromVersion
      store.installedVersion = release.version
      store.installedMin, store.installedMax = release.minB, release.maxB
      store.lastResult = why .. ': ' .. fromVersion .. ' -> ' .. release.version .. ' (CSP build ' .. tostring(buildCode) .. ')'
      for _, s in ipairs(staged) do
        local dest = join(dir, s.rel)
        local old = io.load(dest)
        if old then
          local backup = join(backupRoot, s.rel)
          io.createFileDir(backup)
          io.save(backup, old)
        end
        io.createFileDir(dest)
        if not io.save(dest, s.data) then
          return finish('Install failed writing ' .. s.rel .. '; use Roll back')
        end
      end
      readLocalManifest()
      updater.localVersion = release.version
      finish(store.lastResult)
      if onInstalled then onInstalled(why) end
      return
    end

    web.get(release.base .. f.rel, safe(function (err, response)
      if err or not response or response.status ~= 200 or type(response.body) ~= 'string' then
        return finish('Download failed for ' .. f.rel .. ': ' .. tostring(err or (response and response.status)))
      end
      if sha256Hex(response.body) ~= f.sha then
        return finish('Hash mismatch for ' .. f.rel .. ', update aborted (nothing changed)')
      end
      staged[#staged + 1] = { rel = f.rel, data = response.body }
      nextFile()
    end))
  end
  nextFile()
end

function updater.check(force)
  if not updater.enabled() or updater.busy then return end
  if not force and not updater.isDue() then return end
  -- Record the attempt before anything else: if the script gets reloaded while the request
  -- is in flight, the next instance sees a check already happened and doesn't start another.
  store.lastCheck = os.time()
  store.lastBuild = buildCode
  updater.busy = true
  updater.status = 'Checking for a release for CSP build ' .. tostring(buildCode) .. '...'
  web.get(cfg.updateUrl, safe(function (err, response)
    if err or not response or response.status ~= 200 then
      return finish('Check failed: ' .. tostring(err or (response and response.status)))
    end
    local ok, ini = pcall(ac.INIConfig.parse, response.body)
    if not ok or not ini then return finish('Check failed: manifest is not valid INI') end
    local release = pickRelease(ini)
    local cmp = release and compareVersions(release.version, updater.localVersion) or 0

    if not release then
      if updater.localCompatible() then
        return finish('Up to date (' .. updater.localVersion .. ')')
      end
      return finish('No release published for CSP build ' .. tostring(buildCode)
        .. ' yet; running ' .. updater.localVersion .. ' with self-tests')
    end
    if cmp > 0 then
      updater.status = 'Downloading ' .. release.version .. '...'
      return install(release, 'Updated')
    end
    if cmp < 0 and not updater.localCompatible() then
      updater.status = 'Installed version does not support this CSP; downloading ' .. release.version .. '...'
      return install(release, 'Switched to the release for this CSP')
    end
    finish('Up to date (' .. updater.localVersion .. ', CSP build ' .. tostring(buildCode) .. ')')
  end))
end

---Restores the files the last update replaced (kept in Clarity's state folder, not the filter folder).
---@param silent boolean? @Don't trigger a hot reload (used when the loader rolls back by itself).
function updater.rollback(silent)
  if not caps.feature.updater or not caps.isFn('io.scanDir') or not stateRoot then return false end
  local root = join(stateRoot, 'backup')
  if not io.dirExists(root) then
    updater.status = 'Nothing to roll back'
    return false
  end
  -- Collect first, then write everything in one synchronous step (CSP reloads on changes).
  local files = {}
  local function walk(rel)
    local abs = rel == '' and root or join(root, rel)
    io.scanDir(abs, '*', function (name, attrs)
      local childRel = rel == '' and name or (rel .. '/' .. name)
      if attrs and attrs.isDirectory then
        walk(childRel)
      elseif safeRelPath(childRel) then
        local data = io.load(join(root, childRel))
        if data then files[#files + 1] = { rel = childRel, data = data } end
      end
    end)
  end
  walk('')
  store.installedVersion = ''
  local restored = 0
  for _, f in ipairs(files) do
    local dest = join(dir, f.rel)
    io.createFileDir(dest)
    if io.save(dest, f.data) then restored = restored + 1 end
    if type(io.deleteFile) == 'function' then pcall(io.deleteFile, join(root, f.rel)) end
  end
  store.installedVersion = ''
  readLocalManifest()
  updater.status = 'Rolled back ' .. restored .. ' file(s) to ' .. tostring(store.backupVersion)
  ac.log('Clarity updater: ' .. updater.status)
  if not silent and onInstalled then onInstalled('Rolled back') end
  return true
end

return updater
