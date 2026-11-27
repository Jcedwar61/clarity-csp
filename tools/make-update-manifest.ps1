<#
  Builds an update manifest for Clarity's self-updater.

  Usage:
    .\make-update-manifest.ps1 -BaseUrl https://example.com/clarity/1.1.0/ [-MinCspBuild 0] [-MaxCspBuild 0]

  Upload every file listed in the output next to each other under BaseUrl (keeping
  sub-folders), then upload update.ini wherever CLARITY_UPDATES/URL points.
  Existing releases in update.ini are kept, so you can publish one release per CSP range.
#>
param(
  [Parameter(Mandatory = $true)][string]$BaseUrl,
  [int]$MinCspBuild = 0,
  [int]$MaxCspBuild = 0,
  [string]$Out = (Join-Path $PSScriptRoot '..\update.ini')
)

if (-not $BaseUrl.StartsWith('https://')) { throw 'BaseUrl must be https://' }
if (-not $BaseUrl.EndsWith('/')) { $BaseUrl += '/' }

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$version = (Select-String -Path (Join-Path $root 'manifest.ini') -Pattern '^\s*VERSION\s*=\s*(.+)$').Matches[0].Groups[1].Value.Trim()

$files = Get-ChildItem $root -Recurse -File |
  Where-Object { $_.FullName -notmatch '\\(\.backup|\.update|tools)\\' -and $_.Name -ne 'update.ini' -and $_.Extension -match '^\.(lua|fx|ini|md|txt|png)$' }

# Keep existing releases, append the new one at the next free index.
$existing = if (Test-Path $Out) { [System.IO.File]::ReadAllText([System.IO.Path]::GetFullPath($Out)) } else { '' }
if ($existing -match "(?m)^VERSION=$([regex]::Escape($version))\s*$") {
  throw "Version $version is already in $Out. Bump VERSION in manifest.ini first."
}
$index = 0
while ($existing -match "\[RELEASE_$index\]") { $index++ }

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine("[RELEASE_$index]")
[void]$sb.AppendLine("VERSION=$version")
[void]$sb.AppendLine("MIN_CSP_BUILD=$MinCspBuild")
[void]$sb.AppendLine("MAX_CSP_BUILD=$MaxCspBuild")
[void]$sb.AppendLine("BASE_URL=$BaseUrl")
[void]$sb.AppendLine()
$i = 0
foreach ($f in $files) {
  $rel = $f.FullName.Substring($root.Length + 1).Replace('\', '/')
  $hash = (Get-FileHash $f.FullName -Algorithm SHA256).Hash.ToLower()
  [void]$sb.AppendLine("[RELEASE_${index}_FILE_$i]")
  [void]$sb.AppendLine("PATH=$rel")
  [void]$sb.AppendLine("SHA256=$hash")
  [void]$sb.AppendLine()
  Write-Host "  $rel  $hash"
  $i++
}

# UTF-8 without BOM: a BOM would end up glued to the first section name when CSP parses it.
$text = ($existing.TrimEnd() + "`n`n" + $sb.ToString()).TrimStart() -replace "`r`n", "`n"
[System.IO.File]::WriteAllText([System.IO.Path]::GetFullPath($Out), $text, (New-Object System.Text.UTF8Encoding $false))
Write-Host "Release $index ($version, $i files) written to $Out"
