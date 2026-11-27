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

local function readLocalManifest()
  updater.localVersion, localMin, localMax = '0', 0, 0
  if not caps.isFn('ac.INIConfig.load') then return end
  local ok, ini = pcall(ac.INIConfig.load, join(dir, 'manifest.ini'))
  if not ok or not ini then return end
  updater.localVersion = tostring(ini:get('ABOUT', 'VERSION', '0'))
  localMin = tonumber(ini:get('COMPAT', 'MIN_CSP_BUILD', 0)) or 0
  localMax = tonumber(ini:get('COMPAT', 'MAX_CSP_BUILD', 0)) or 0
  -- A release installed by the updater records its real CSP range here.
  if store and store.installedVersion == updater.localVersion then
    localMin, localMax = store.installedMin, store.installedMax
  end
end

---@param settings {updateUrl: string, updateOnCspChange: boolean, updateIntervalHours: number}
---@param installedCallback fun(reason: string) @Called after files were replaced, to hot-reload.
function updater.init(capsTable, scriptDir, settings, build, installedCallback)
  caps, dir, cfg, buildCode, onInstalled = capsTable, scriptDir, settings, build, installedCallback
  if caps.storage then
    local ok, s = pcall(ac.storage, {
      lastCheck = 0, lastBuild = 0, lastResult = '', backupVersion = '',
      installedVersion = '', installedMin = 0, installedMax = 0,
    }, 'clarity.update.')
    if ok then store = s end
  end
  store = store or { lastCheck = 0, lastBuild = 0, lastResult = '', backupVersion = '',
    installedVersion = '', installedMin = 0, installedMax = 0 }

  readLocalManifest()
  updater.cspChanged = store.lastBuild ~= 0 and store.lastBuild ~= build

  if not caps.feature.updater then
    updater.status = 'Unavailable on this CSP build (needs web + IO APIs)'
  elseif not cfg.updateUrl or cfg.updateUrl == '' then
    updater.status = 'Not configured: set an update URL to receive releases for other CSP versions'
  elseif not cfg.updateUrl:lower():find('^https://') then
    updater.status = 'Disabled: update URL must start with https://'
  else
    updater.status = store.lastResult ~= '' and store.lastResult or 'Idle'
  end
end

function updater.enabled()
  return caps ~= nil and caps.feature.updater == true and type(cfg.updateUrl) == 'string'
    and cfg.updateUrl:lower():find('^https://') ~= nil
end

---True if the installed Clarity release declares support for the running CSP build.
function updater.localCompatible()
  return inRange(buildCode, localMin, localMax)
end

function updater.isDue()
  if not updater.enabled() or updater.busy then return false end
  if store.lastBuild ~= buildCode and (cfg.updateOnCspChange ~= false or not updater.localCompatible()) then
    return true
  end
  return os.time() - (store.lastCheck or 0) > (cfg.updateIntervalHours or 24) * 3600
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

  local staged = {}
  local index = 0
  local function nextFile()
    index = index + 1
    local f = release.files[index]
    if not f then
      -- Everything downloaded and verified: clear the previous backup, back up, move into place.
      local fromVersion = updater.localVersion
      for _, s in ipairs(staged) do
        local dest = join(dir, s.rel)
        local backup = join(dir, '.backup/' .. s.rel)
        if io.fileExists(dest) then
          io.createFileDir(backup)
          io.move(dest, backup, true)
        end
        io.createFileDir(dest)
        if not io.move(s.tmp, dest, true) then
          return finish('Install failed moving ' .. s.rel .. '; use Roll back')
        end
      end
      store.backupVersion = fromVersion
      store.installedVersion = release.version
      store.installedMin, store.installedMax = release.minB, release.maxB
      readLocalManifest()
      updater.localVersion = release.version
      finish(why .. ': ' .. fromVersion .. ' -> ' .. release.version .. ' (CSP build ' .. tostring(buildCode) .. ')')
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
      local tmp = join(dir, '.update/' .. f.rel)
      io.createFileDir(tmp)
      if not io.save(tmp, response.body) then
        return finish('Could not stage ' .. f.rel)
      end
      staged[#staged + 1] = { rel = f.rel, tmp = tmp }
      nextFile()
    end))
  end
  nextFile()
end

function updater.check(force)
  if not updater.enabled() or updater.busy then return end
  if not force and not updater.isDue() then return end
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

---Restores files saved in `.backup/` by the last update.
---@param silent boolean? @Don't trigger a hot reload (used when the loader rolls back by itself).
function updater.rollback(silent)
  if not caps.feature.updater or not caps.isFn('io.scanDir') then return false end
  local root = join(dir, '.backup')
  if not io.dirExists(root) then
    updater.status = 'Nothing to roll back'
    return false
  end
  local restored = 0
  local function walk(rel)
    local abs = rel == '' and root or join(root, rel)
    io.scanDir(abs, '*', function (name, attrs)
      local childRel = rel == '' and name or (rel .. '/' .. name)
      if attrs and attrs.isDirectory then
        walk(childRel)
      elseif safeRelPath(childRel) then
        local dest = join(dir, childRel)
        io.createFileDir(dest)
        if io.move(join(root, childRel), dest, true) then restored = restored + 1 end
      end
    end)
  end
  walk('')
  store.installedVersion = ''
  readLocalManifest()
  updater.status = 'Rolled back ' .. restored .. ' file(s) to ' .. tostring(store.backupVersion)
  ac.log('Clarity updater: ' .. updater.status)
  if not silent and onInstalled then onInstalled('Rolled back') end
  return true
end

return updater
