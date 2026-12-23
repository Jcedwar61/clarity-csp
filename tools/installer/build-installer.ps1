<#
  Builds dist\Clarity-Setup.exe: the setup wizard, with the uninstaller inside it.

  Usage:
    .\tools\installer\build-installer.ps1

  Needs NSIS 3 (https://nsis.sourceforge.io). The version comes from manifest.ini. If 7-Zip is
  installed, every file inside the installer is checked against the repository byte for byte.
  Clarity-Setup.exe /S installs without windows; see clarity.nsi for the other switches.
#>
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path

function Find-Tool([string]$name, [string[]]$places) {
  $cmd = Get-Command $name -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  foreach ($p in $places) { if (Test-Path $p) { return $p } }
  return $null
}

$makensis = Find-Tool 'makensis.exe' @("${env:ProgramFiles(x86)}\NSIS\makensis.exe", "$env:ProgramFiles\NSIS\makensis.exe")
if (-not $makensis) { throw 'makensis.exe not found: install NSIS 3 from https://nsis.sourceforge.io' }

$version = (Select-String -Path (Join-Path $root 'manifest.ini') -Pattern '^\s*VERSION\s*=\s*(.+)$').Matches[0].Groups[1].Value.Trim()
if ($version -notmatch '^\d+(\.\d+){0,3}$') { throw "manifest.ini VERSION '$version' is not a number like 1.2.3" }
$parts = @($version.Split('.')) + @('0', '0', '0')
$viVersion = ($parts[0..3]) -join '.'

$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Force $dist | Out-Null
$out = Join-Path $dist 'Clarity-Setup.exe'

& $makensis /V2 /WX "/DVERSION=$version" "/DVIVERSION=$viVersion" "/DSRC=$root" "/DOUT=$out" (Join-Path $PSScriptRoot 'clarity.nsi')
if ($LASTEXITCODE -ne 0) { throw "makensis failed ($LASTEXITCODE)" }

# What the installer must hold: the files the self-updater serves.
$wanted = '^(filter\.lua|manifest\.ini|settings\.ini|README\.md|core\\[^\\]+\.lua|lib\\[^\\]+\.lua|shaders\\[^\\]+\.fx)$'
$files = Get-ChildItem $root -Recurse -File | Where-Object { $_.FullName.Substring($root.Length + 1) -match $wanted }

$sevenZip = Find-Tool '7z.exe' @("$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe")
if ($sevenZip) {
  # 7-Zip reads NSIS installers; Clarity's files sit under "$0" in them (the filter folder).
  $check = Join-Path ([System.IO.Path]::GetTempPath()) ('clarity-setup-check-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory $check | Out-Null
  try {
    & $sevenZip x -y "-o$check" $out | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "7-Zip could not read $out" }
    $base = Join-Path $check '$0'
    foreach ($f in $files) {
      $rel = $f.FullName.Substring($root.Length + 1)
      $copy = Join-Path $base $rel
      if (-not (Test-Path -LiteralPath $copy)) { throw "Missing inside the installer: $rel" }
      if ((Get-FileHash -LiteralPath $copy).Hash -ne (Get-FileHash -LiteralPath $f.FullName).Hash) { throw "Differs inside the installer: $rel" }
    }
    $extra = Get-ChildItem -LiteralPath $base -Recurse -File |
      ForEach-Object { $_.FullName.Substring($base.Length + 1) } |
      Where-Object { $_ -notmatch $wanted -and $_ -notmatch '^Uninstall Clarity\.exe' }
    if ($extra) { throw "Unexpected files inside the installer: $($extra -join ', ')" }
  }
  finally {
    Remove-Item -LiteralPath $check -Recurse -Force
  }
  Write-Host "Checked: all $($files.Count) files inside match the repository."
}
else {
  Write-Host 'Contents not checked: 7-Zip is not installed.'
}

Write-Host "Built $out (Clarity $version, $((Get-Item $out).Length) bytes)."
