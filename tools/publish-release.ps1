<#
  Publishes a Clarity release to GitHub so installed copies pick it up.

  Usage (from anywhere):
    .\tools\publish-release.ps1 -Version 1.0.1
    .\tools\publish-release.ps1 -Version 0.9.5 -MinCspBuild 2500 -MaxCspBuild 3000   # release for older CSPs

  What it does:
    1. sets VERSION (and the [COMPAT] range) in manifest.ini;
    2. commits, tags v<Version> and pushes the tag (files are served from that tag);
    3. appends the release with SHA-256 hashes to update.ini and pushes it to main.

  Installed copies check update.ini when the CSP version changes and every 24 h,
  then install the newest release whose CSP range covers the installed CSP.
#>
param(
  [Parameter(Mandatory = $true)][string]$Version,
  [int]$MinCspBuild = 0,
  [int]$MaxCspBuild = 0
)

$ErrorActionPreference = 'Stop'
# git writes progress to stderr; never let that count as a failure, check exit codes instead.
function Invoke-Git { $ErrorActionPreference = 'Continue'; & git @args 2>&1 | ForEach-Object { "$_" }; if ($LASTEXITCODE -ne 0) { throw "git $args failed ($LASTEXITCODE)" } }
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Push-Location $root
try {
  if (git status --porcelain -- . ':!update.ini') { throw 'Commit or stash your changes first; the release must match a clean tree.' }
  $remote = git remote get-url origin
  if ($remote -notmatch 'github\.com[:/]([^/]+)/([^/.]+)') { throw "origin is not a GitHub repo: $remote" }
  $owner, $repo = $Matches[1], $Matches[2]
  $tag = "v$Version"
  if (git tag --list $tag) { throw "Tag $tag already exists." }

  $utf8 = New-Object System.Text.UTF8Encoding $false
  $manifestPath = Join-Path $root 'manifest.ini'
  $m = [System.IO.File]::ReadAllText($manifestPath)
  $m = $m -replace '(?m)^(VERSION\s*=\s*).*$', "`${1}$Version"
  $m = $m -replace '(?m)^(MIN_CSP_BUILD\s*=\s*).*$', "`${1}$MinCspBuild"
  $m = $m -replace '(?m)^(MAX_CSP_BUILD\s*=\s*).*$', "`${1}$MaxCspBuild"
  [System.IO.File]::WriteAllText($manifestPath, $m, $utf8)

  Invoke-Git add manifest.ini
  Invoke-Git commit -m "Release $Version"
  Invoke-Git tag $tag
  Invoke-Git push origin HEAD
  Invoke-Git push origin $tag

  & (Join-Path $PSScriptRoot 'make-update-manifest.ps1') `
    -BaseUrl "https://raw.githubusercontent.com/$owner/$repo/$tag/" `
    -MinCspBuild $MinCspBuild -MaxCspBuild $MaxCspBuild

  Invoke-Git add update.ini
  Invoke-Git commit -m "Publish $Version in update.ini"
  Invoke-Git push origin HEAD
  Write-Host "Published $tag. Installed copies will pick it up on their next check."
}
finally {
  Pop-Location
}
