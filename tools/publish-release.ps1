<#
  Publishes a Clarity release to GitHub so installed copies pick it up.

  Usage (from anywhere):
    .\tools\publish-release.ps1 -Version 1.0.1
    .\tools\publish-release.ps1 -Version 0.9.5 -MinCspBuild 2500 -MaxCspBuild 3000   # release for older CSPs

  What it does:
    1. sets VERSION (and the [COMPAT] range) in manifest.ini;
    2. commits, tags v<Version> and pushes the tag (files are served from that tag);
    3. appends the release with SHA-256 hashes to update.ini and pushes it to main;
    4. builds dist\Clarity-Setup.exe and, if the GitHub CLI (gh) is installed, attaches it to a
       GitHub release for the tag. Skip with -NoInstaller.

  Before anything is changed it runs tools\tests (Lua tests need "pip install lupa", the shader
  check needs the Windows SDK and the game). A failing test stops the release; a test that
  can't run only prints a warning. Skip with -SkipTests.

  Installed copies check update.ini when the CSP version changes and every 24 h,
  then install the newest release whose CSP range covers the installed CSP.
#>
param(
  [Parameter(Mandatory = $true)][string]$Version,
  [int]$MinCspBuild = 0,
  [int]$MaxCspBuild = 0,
  [switch]$SkipTests,
  [switch]$NoInstaller
)

$ErrorActionPreference = 'Stop'
# git writes progress to stderr; never let that count as a failure, check exit codes instead.
function Invoke-Git { $ErrorActionPreference = 'Continue'; & git @args 2>&1 | ForEach-Object { "$_" }; if ($LASTEXITCODE -ne 0) { throw "git $args failed ($LASTEXITCODE)" } }
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Push-Location $root
try {
  if (git status --porcelain -- . ':!update.ini') { throw 'Commit or stash your changes first; the release must match a clean tree.' }
  # Installed copies read update.ini from main, so a release made anywhere else never reaches them.
  if ((git rev-parse --abbrev-ref HEAD) -ne 'main') { throw 'Switch to main first: installed copies read update.ini from main.' }
  $remote = git remote get-url origin
  if ($remote -notmatch 'github\.com[:/]([^/]+)/([^/.]+)') { throw "origin is not a GitHub repo: $remote" }
  $owner, $repo = $Matches[1], $Matches[2]
  $tag = "v$Version"
  if (git tag --list $tag) { throw "Tag $tag already exists." }

  if (-not $SkipTests) {
    cmd /c 'python -c "import lupa" >nul 2>&1'
    if ($LASTEXITCODE -eq 0) {
      & python (Join-Path $PSScriptRoot 'tests\run_tests.py')
      if ($LASTEXITCODE -ne 0) { throw 'Lua tests failed: nothing was released.' }
    } else {
      Write-Warning 'Lua tests not run: python with lupa was not found (pip install lupa).'
    }
    cmd /c 'python --version >nul 2>&1'
    if ($LASTEXITCODE -eq 0) {
      & python (Join-Path $PSScriptRoot 'tests\check_shaders.py')
      if ($LASTEXITCODE -eq 1) { throw 'A shader does not compile: nothing was released.' }
    } else {
      Write-Warning 'Shaders not checked: python was not found.'
    }
  }

  $utf8 = New-Object System.Text.UTF8Encoding $false
  $manifestPath = Join-Path $root 'manifest.ini'
  $m = [System.IO.File]::ReadAllText($manifestPath)
  $m = $m -replace '(?m)^(VERSION\s*=\s*).*$', "`${1}$Version"
  $m = $m -replace '(?m)^(MIN_CSP_BUILD\s*=\s*).*$', "`${1}$MinCspBuild"
  $m = $m -replace '(?m)^(MAX_CSP_BUILD\s*=\s*).*$', "`${1}$MaxCspBuild"
  [System.IO.File]::WriteAllText($manifestPath, $m, $utf8)

  Invoke-Git add manifest.ini
  # Nothing to commit when manifest.ini has this version already, as after a release that stopped halfway.
  & git diff --cached --quiet
  if ($LASTEXITCODE -ne 0) { Invoke-Git commit -m "Release $Version" }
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

  # The release is out at this point, so a problem with the installer only warns.
  if (-not $NoInstaller) {
    try {
      & (Join-Path $PSScriptRoot 'installer\build-installer.ps1')
      $setup = Join-Path $root 'dist\Clarity-Setup.exe'
      if (Get-Command gh -ErrorAction SilentlyContinue) {
        & gh release create $tag $setup --title "Clarity $Version" --notes "Run Clarity-Setup.exe to install Clarity or update it. Copies that are already installed update themselves."
        if ($LASTEXITCODE -ne 0) { throw "gh release create failed ($LASTEXITCODE)" }
        Write-Host "GitHub release $tag created with Clarity-Setup.exe."
      } else {
        Write-Host "Installer built: $setup. Install the GitHub CLI (gh) to have it attached to a GitHub release."
      }
    } catch {
      Write-Warning "Installer step failed: $_"
    }
  }
}
finally {
  Pop-Location
}
