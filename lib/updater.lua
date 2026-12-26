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
    - replaced files are backed up in Clarity's state folder; `updater.rollback()` restores them;
    - a version that was rolled back is not installed again on the same CSP build, unless the
      user asks for it with "Check for updates now";
    - files are only replaced in menus, pause or replays (CSP reloads the filter when they
      change), never while driving. See updater.tick().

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
local staged -- verified download waiting for a safe moment: { release, files, why }
local generation = 0 -- raised by a rollback: a download that was under way must not install after it

local function storeLayout()
  return {
    lastCheck = 0, lastBuild = 0, lastResult = '', lastFailed = false,
    backupVersion = '', backupAdded = '', -- backupAdded: files the last update added (a,b,c)
    installedVersion = '', installedMin = 0, installedMax = 0,
    skipVersion = '', skipBuild = 0, -- rolled back on this CSP build: don't install it again
    pendingVersion = '',             -- downloaded, but the session ended before it was applied
  }
end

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
    if not ok then finish('Updater error: ' .. tostring(err), true) end
  end
end

---Starts a request. An error here must not leave the updater "busy" for the rest of the session.
local function request(url, callback)
  local ok, err = pcall(web.get, url, safe(callback))
  if not ok then finish('Request failed: ' .. tostring(err), true) end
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
    local ok, s, p = pcall(storeLib.open, 'updater', storeLayout())
    if ok and s then store, persistent = s, p end
    stateRoot = storeLib.root()
  end
  store = store or storeLayout()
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
local RETRY_HOURS = 1 -- after a failed check or download (offline, server error)

function updater.isDue()
  if not updater.enabled() or updater.busy or staged then return false end
  if store.pendingVersion ~= '' then return true end -- cleared when the check starts
  local sinceLast = os.time() - (store.lastCheck or 0)
  if store.lastBuild ~= buildCode and (cfg.updateOnCspChange ~= false or not updater.localCompatible()) then
    -- A CSP change is checked once, right away (lastBuild is recorded when the check starts).
    return true
  end
  if sinceLast < 0 then return true end -- the system clock was moved back
  if sinceLast < MIN_SECONDS_BETWEEN_CHECKS then return false end
  local hours = cfg.updateIntervalHours or 24
  if store.lastFailed then hours = math.min(hours, RETRY_HOURS) end
  return sinceLast > hours * 3600
end

function finish(msg, failed)
  updater.busy = false
  updater.status = msg
  store.lastResult = msg
  store.lastFailed = failed == true
  store.lastCheck = os.time()
  store.lastBuild = buildCode
  ac.log('Clarity updater: ' .. msg)
end

local function isSkipped(version)
  return store.skipVersion ~= '' and store.skipBuild == buildCode
    and compareVersions(version, store.skipVersion) == 0
end

local function skipNote()
  if store.skipVersion == '' or store.skipBuild ~= buildCode or store.skipVersion == updater.localVersion then return '' end
  return '; skipping ' .. store.skipVersion .. ', which was rolled back'
end

local function pickRelease(ini, includeSkipped)
  local best
  for i = 0, 4095 do
    local sec = 'RELEASE_' .. i
    local version = tostring(ini:get(sec, 'VERSION', ''))
    if version == '' then break end
    local minB = tonumber(ini:get(sec, 'MIN_CSP_BUILD', 0)) or 0
    local maxB = tonumber(ini:get(sec, 'MAX_CSP_BUILD', 0)) or 0
    if inRange(buildCode, minB, maxB) and (includeSkipped or not isSkipped(version)) and (not best or compareVersions(version, best.version) > 0) then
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

---Lists every restorable file under `root` as { rel = , data = }.
local function readTree(root)
  local files = {}
  local function walk(rel)
    io.scanDir(rel == '' and root or join(root, rel), '*', function (name, attrs)
      local childRel = rel == '' and name or (rel .. '/' .. name)
      if attrs and attrs.isDirectory then
        walk(childRel)
      elseif safeRelPath(childRel) then
        local data = io.load(join(root, childRel))
        if data then files[#files + 1] = { rel = childRel, data = data } end
      end
    end)
  end
  if caps.isFn('io.scanDir') and io.dirExists(root) then walk('') end
  return files
end

local function backupDir() return join(stateRoot, 'backup') end

local function deleteBackup(files)
  if type(io.deleteFile) ~= 'function' then return end
  for _, f in ipairs(files) do pcall(io.deleteFile, join(backupDir(), f.rel)) end
end

---Writes files into the filter folder in one synchronous step, because CSP reloads the filter
---on any change there. Returns the relative path of the first file that failed, if any.
local function writeFiles(files)
  local failed
  for _, f in ipairs(files) do
    local dest = join(dir, f.rel)
    io.createFileDir(dest)
    if not io.save(dest, f.data) then failed = failed or f.rel end
  end
  return failed
end

---Deletes the files the last update added (it had nothing to back up for them).
local function removeAdded()
  if type(io.deleteFile) == 'function' then
    for rel in string.gmatch(store.backupAdded or '', '[^,]+') do
      if safeRelPath(rel) then pcall(io.deleteFile, join(dir, rel)) end
    end
  end
  store.backupAdded = ''
end

---Replaces the installed files with the staged release.
local function apply()
  local release, files, why = staged.release, staged.files, staged.why
  staged = nil
  local fromVersion = updater.localVersion

  -- Leftovers of an older update must not end up in this backup.
  deleteBackup(readTree(backupDir()))
  store.backupVersion, store.backupAdded = '', ''
  local backup, added = {}, {}
  for _, f in ipairs(files) do
    local old = io.load(join(dir, f.rel))
    if not old then
      if not f.rel:find(',', 1, true) then added[#added + 1] = f.rel end
    else
      local path = join(backupDir(), f.rel)
      io.createFileDir(path)
      if not io.save(path, old) then
        store.pendingVersion = ''
        return finish('Update to ' .. release.version .. ' cancelled: could not back up ' .. f.rel .. ' (nothing changed)', true)
      end
      backup[#backup + 1] = { rel = f.rel, data = old }
    end
  end

  -- Record the outcome before writing: the reload CSP triggers after the writes must find it.
  store.backupVersion = fromVersion
  store.backupAdded = table.concat(added, ',')
  store.pendingVersion = ''
  store.installedVersion = release.version
  store.installedMin, store.installedMax = release.minB, release.maxB
  if isSkipped(release.version) then store.skipVersion = '' end
  store.lastResult = why .. ': ' .. fromVersion .. ' -> ' .. release.version .. ' (CSP build ' .. tostring(buildCode) .. ')'

  local failed = writeFiles(files)
  if failed then
    store.installedVersion = ''
    local stuck = writeFiles(backup)
    removeAdded()
    readLocalManifest()
    if stuck then
      return finish('Update failed writing ' .. failed .. ', and ' .. stuck .. ' could not be restored; reinstall Clarity', true)
    end
    deleteBackup(backup)
    store.backupVersion = ''
    return finish('Update failed writing ' .. failed .. '; ' .. fromVersion .. ' was restored', true)
  end

  readLocalManifest()
  updater.localVersion = release.version
  finish(store.lastResult)
  if onInstalled then onInstalled(why) end
end

---Version that is downloaded and waiting to be applied, or nil.
function updater.waiting()
  return staged and staged.release.version or nil
end

---Called by the loader every frame while an update is waiting.
---@param safeMoment boolean @True in menus, pause and replays.
function updater.tick(safeMoment)
  if staged and safeMoment then updater.applyNow() end
end

function updater.applyNow()
  if not staged then return end
  local ok, err = pcall(apply)
  if not ok then finish('Updater error: ' .. tostring(err), true) end
end

local function install(release, why)
  if not release.base:lower():find('^https://') then return finish('Rejected: BASE_URL is not HTTPS') end
  local base = release.base
  if base:sub(-1) ~= '/' then base = base .. '/' end
  if #release.files == 0 then return finish('Rejected: release has no files') end
  for _, f in ipairs(release.files) do
    f.rel = safeRelPath(f.path)
    if not f.rel then return finish('Rejected: unsafe path "' .. tostring(f.path) .. '"') end
    if #f.sha ~= 64 then return finish('Rejected: missing SHA-256 for ' .. f.rel) end
  end

  -- Downloads are verified and kept in memory (files are small); nothing is written until
  -- every file is ready and the loader says it's a safe moment.
  local files = {}
  local index = 0
  local mine = generation
  local function nextFile()
    if mine ~= generation then
      updater.busy = false -- rolled back meanwhile: drop the download, keep the rollback's status
      return
    end
    index = index + 1
    local f = release.files[index]
    if not f then
      staged = { release = release, files = files, why = why }
      -- If the session ends before it's applied, check again on the next load.
      store.pendingVersion = release.version
      finish('Clarity ' .. release.version .. ' is ready: it installs when you pause or open the menu')
      return
    end

    request(base .. f.rel, function (err, response)
      if err or not response or response.status ~= 200 or type(response.body) ~= 'string' then
        return finish('Download failed for ' .. f.rel .. ': ' .. tostring(err or (response and response.status)), true)
      end
      if sha256Hex(response.body) ~= f.sha then
        return finish('Hash mismatch for ' .. f.rel .. ', update aborted (nothing changed)', true)
      end
      files[#files + 1] = { rel = f.rel, data = response.body }
      nextFile()
    end)
  end
  nextFile()
end

function updater.check(force)
  if not updater.enabled() or updater.busy or staged then return end
  if not force and not updater.isDue() then return end
  -- Record the attempt before anything else: if the script gets reloaded while the request
  -- is in flight, the next instance sees a check already happened and doesn't start another.
  store.lastCheck = os.time()
  store.lastBuild = buildCode
  store.pendingVersion = ''
  updater.busy = true
  updater.status = 'Checking for a release for CSP build ' .. tostring(buildCode) .. '...'
  local mine = generation
  request(cfg.updateUrl, function (err, response)
    if mine ~= generation then
      updater.busy = false -- rolled back meanwhile: this check no longer counts
      return
    end
    if err or not response or response.status ~= 200 then
      return finish('Check failed: ' .. tostring(err or (response and response.status)), true)
    end
    local ok, ini = pcall(ac.INIConfig.parse, response.body)
    if not ok or not ini then return finish('Check failed: manifest is not valid INI', true) end
    local release = pickRelease(ini, force)
    local cmp = release and compareVersions(release.version, updater.localVersion) or 0

    if not release then
      if updater.localCompatible() then
        return finish('Up to date (' .. updater.localVersion .. skipNote() .. ')')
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
    finish('Up to date (' .. updater.localVersion .. ', CSP build ' .. tostring(buildCode) .. skipNote() .. ')')
  end)
end

---True if the last update can be rolled back.
function updater.canRollback()
  -- Only while the installed files are the ones that update wrote: after installing another
  -- version by hand or with the setup, the backup would restore a mix of two versions.
  return caps ~= nil and caps.feature.updater == true and caps.isFn('io.scanDir')
    and stateRoot ~= nil and store.backupVersion ~= '' and store.installedVersion == updater.localVersion
end

---Restores the files the last update replaced (kept in Clarity's state folder, not the filter folder).
---The version being removed won't be installed again on this CSP build unless the user asks for it.
---@param silent boolean? @Don't trigger a hot reload (used when the loader rolls back by itself).
function updater.rollback(silent)
  if not caps.feature.updater or not caps.isFn('io.scanDir') or not stateRoot then return false end
  local files = readTree(backupDir())
  if #files == 0 or (not silent and not updater.canRollback()) then
    updater.status = 'Nothing to roll back'
    return false
  end
  local fromVersion, toVersion = updater.localVersion, store.backupVersion
  -- Second try, after the first one restored the version number but not every file.
  if fromVersion == toVersion and store.skipVersion ~= '' then fromVersion = store.skipVersion end
  staged = nil
  generation = generation + 1
  -- Record first: the reload CSP triggers after the writes must find it.
  store.pendingVersion = ''
  store.installedVersion = ''
  store.skipVersion, store.skipBuild = fromVersion, buildCode
  store.lastResult = 'Rolled back from ' .. fromVersion .. ' to ' .. (toVersion ~= '' and toVersion or 'the previous version')

  local failed = writeFiles(files)
  if not failed then removeAdded() end
  readLocalManifest()
  if failed then
    -- Keep the backup, and the version it belongs to, so it can be tried again.
    store.installedVersion = updater.localVersion
    store.installedMin, store.installedMax = localMin, localMax
    store.lastResult = 'Roll back failed writing ' .. failed .. '; try again'
  else
    deleteBackup(files)
    store.backupVersion = ''
  end
  updater.status = store.lastResult
  ac.log('Clarity updater: ' .. updater.status)
  if not silent and onInstalled then onInstalled('Rolled back') end
  return failed == nil
end

return updater
