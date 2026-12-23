<#
  Tests the setup wizard and the uninstaller without touching the real game.

  It builds a test copy of the installer (with its own entry in Settings > Apps, so a real
  install of Clarity is left alone), then installs, reinstalls and uninstalls it silently
  against a made-up Assetto Corsa folder and Documents folder in the temp folder.

    .\tools\tests\test_installer.ps1

  Needs NSIS 3. Exit code: the number of failed checks.
#>
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$makensis = @((Get-Command makensis.exe -ErrorAction SilentlyContinue).Source,
  "${env:ProgramFiles(x86)}\NSIS\makensis.exe", "$env:ProgramFiles\NSIS\makensis.exe") |
  Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $makensis) { throw 'makensis.exe not found: install NSIS 3 from https://nsis.sourceforge.io' }

$id = 'ClarityCSP-Test'
$key = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$id"
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('clarity-installer-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $work | Out-Null

$fail = 0
function Check([string]$what, [bool]$ok) { if ($ok) { "ok    $what" } else { $script:fail++; "FAIL  $what" } }
function Run([string]$exe, [string]$arguments) { (Start-Process -FilePath $exe -ArgumentList $arguments -Wait -PassThru).ExitCode }

try {
  $setup = Join-Path $work 'Clarity-Setup-Test.exe'
  & $makensis /V1 /WX /DVERSION=0.0.0 /DVIVERSION=0.0.0.0 "/DUNINST_ID=$id" "/DSRC=$root" "/DOUT=$setup" (Join-Path $root 'tools\installer\clarity.nsi')
  if ($LASTEXITCODE -ne 0) { throw "makensis failed ($LASTEXITCODE)" }

  $ac = Join-Path $work 'ac'; $docs = Join-Path $work 'docs'; $empty = Join-Path $work 'empty'
  $pp = Join-Path $ac 'extension\lua\pp-filters'; $cl = Join-Path $pp 'clarity'
  $state = Join-Path $docs 'cfg\extension\state'
  $ini = Join-Path $docs 'cfg\extension\graphics_adjustments.ini'
  $un = Join-Path $cl 'Uninstall Clarity.exe'
  foreach ($d in @((Join-Path $pp 'pure'), $empty)) { New-Item -ItemType Directory -Force $d | Out-Null }
  Set-Content (Join-Path $ac 'acs.exe') 'not the real game'
  Set-Content (Join-Path $pp 'pure\filter.lua') '-- pure'

  function Reset-Docs([string]$slot) {
    foreach ($d in @((Join-Path $state 'clarity\backup\core'), (Join-Path $state 'lua\pp_filters'))) { New-Item -ItemType Directory -Force $d | Out-Null }
    Set-Content $ini "[ANTIALIASING]`r`nFFXCAS_PASS=1`r`n$slot" -Encoding ascii
    foreach ($f in @('clarity\guard.ini', 'clarity\updater.ini', 'clarity\live.ini', 'clarity\backup\core\main.lua', 'lua\pp_filters\clarity__settings.ini')) {
      Set-Content (Join-Path $state $f) 'x'
    }
  }
  function Slot([string]$k) { $m = Select-String -Path $ini -Pattern "^$k=(.*)$"; if ($m) { $m.Matches[0].Groups[1].Value } else { '' } }
  Reset-Docs "`r`n[SCRIPTABLE_FILTER]`r`nENABLED=1`r`nIMPLEMENTATION=pure`r`n"

  Check 'silent install without Assetto Corsa exits with 2' ((Run $setup "/S /DOCS=$docs /D=$empty") -eq 2)
  Check '  and installs nothing' (-not (Test-Path (Join-Path $empty 'extension')))

  Check 'install with /NOACTIVATE succeeds' ((Run $setup "/S /NOACTIVATE /DOCS=$docs /D=$ac") -eq 0)
  Check '  files are in the filter folder' ((Test-Path (Join-Path $cl 'filter.lua')) -and (Test-Path (Join-Path $cl 'core\main.lua')) -and (Test-Path (Join-Path $cl 'lib\updater.lua')) -and (Test-Path (Join-Path $cl 'shaders\final.fx')) -and (Test-Path $un))
  Check '  filter slot is left on pure' ((Slot 'IMPLEMENTATION') -eq 'pure')
  Check '  shows in Settings > Apps' ((Get-ItemProperty $key).DisplayName -eq 'Clarity for Assetto Corsa')

  Set-Content (Join-Path $cl 'core\removed-in-this-version.lua') 'old'
  Set-Content (Join-Path $cl 'my-notes.txt') 'mine'
  Check 'install over it succeeds' ((Run $setup "/S /DOCS=$docs /D=$ac") -eq 0)
  Check '  a file the new version no longer has is gone' (-not (Test-Path (Join-Path $cl 'core\removed-in-this-version.lua')))
  Check '  the old copy''s update backup is gone' (-not (Test-Path (Join-Path $state 'clarity\updater.ini')) -and -not (Test-Path (Join-Path $state 'clarity\backup')))
  Check '  self-test results and settings are kept' ((Test-Path (Join-Path $state 'clarity\guard.ini')) -and (Test-Path (Join-Path $state 'clarity\live.ini')))
  Check '  filter slot is now clarity, enabled' (((Slot 'IMPLEMENTATION') -eq 'clarity') -and ((Slot 'ENABLED') -eq '1'))
  Check '  other CSP settings are untouched' ((Slot 'FFXCAS_PASS') -eq '1')
  Check 'installing again keeps pure as the filter to restore' (((Run $setup "/S /DOCS=$docs /D=$ac") -eq 0) -and ((Get-ItemProperty $key).PreviousFilter -eq 'pure'))

  Set-Content (Join-Path $cl 'manifest.ini') "[ABOUT]`r`nVERSION = 9.9.9`r`n"
  Check 'silent install over a newer version replaces it' (((Run $setup "/S /DOCS=$docs /D=$ac") -eq 0) -and ((Get-Content (Join-Path $cl 'manifest.ini') -Raw) -notmatch '9\.9\.9'))

  Check 'uninstall succeeds' ((Run $un "/S /DOCS=$docs _?=$cl") -eq 0)
  Check '  Clarity files are gone' (-not (Test-Path (Join-Path $cl 'filter.lua')) -and -not (Test-Path (Join-Path $cl 'core')) -and -not (Test-Path (Join-Path $cl 'lib')) -and -not (Test-Path (Join-Path $cl 'shaders')))
  Check '  a file that is not Clarity''s is kept' ((Get-Content (Join-Path $cl 'my-notes.txt')) -eq 'mine')
  Check '  the other filter is untouched' (Test-Path (Join-Path $pp 'pure\filter.lua'))
  Check '  filter slot is back on pure, enabled' (((Slot 'IMPLEMENTATION') -eq 'pure') -and ((Slot 'ENABLED') -eq '1'))
  Check '  self-test state and backups are gone' (-not (Test-Path (Join-Path $state 'clarity\guard.ini')) -and -not (Test-Path (Join-Path $state 'clarity\updater.ini')) -and -not (Test-Path (Join-Path $state 'clarity\backup')))
  Check '  settings are kept' ((Test-Path (Join-Path $state 'clarity\live.ini')) -and (Test-Path (Join-Path $state 'lua\pp_filters\clarity__settings.ini')))
  Check '  gone from Settings > Apps' (-not (Test-Path $key))

  Reset-Docs ''
  Check 'install with no filter set before succeeds' ((Run $setup "/S /DOCS=$docs /D=$ac") -eq 0)
  Check '  filter slot is clarity' ((Slot 'IMPLEMENTATION') -eq 'clarity')
  Check 'uninstall before the next check succeeds' ((Run $un "/S /DOCS=$docs _?=$cl") -eq 0)
  Remove-Item -LiteralPath $ini
  Check 'install when CSP has no graphics_adjustments.ini yet succeeds' ((Run $setup "/S /DOCS=$docs /D=$ac") -eq 0)
  Check '  the file is created as plain text with the filter set' (((Get-Content $ini -Encoding Byte -TotalCount 1) -eq 0x5B) -and ((Slot 'IMPLEMENTATION') -eq 'clarity'))
  Check 'uninstall with /REMOVESETTINGS succeeds' ((Run $un "/S /REMOVESETTINGS /DOCS=$docs _?=$cl") -eq 0)
  Check '  scriptable filters are switched off' (((Slot 'IMPLEMENTATION') -eq '') -and ((Slot 'ENABLED') -eq '0'))
  Check '  settings and the state folder are gone' (-not (Test-Path (Join-Path $state 'clarity')) -and -not (Test-Path (Join-Path $state 'lua\pp_filters\clarity__settings.ini')))
  Check '  gone from Settings > Apps' (-not (Test-Path $key))
}
finally {
  if (Test-Path $key) { Remove-Item -LiteralPath $key -Recurse -Force }   # the test build's own entry
  Remove-Item -LiteralPath $work -Recurse -Force
}
"$fail failed"
exit $fail
