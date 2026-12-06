<#
ClaudeBridged - one-command installer.

Usage:
  irm https://raw.githubusercontent.com/Anish-132/ClaudecodeBridged/main/bootstrap.ps1 | iex

What this does, in order:
  1. Finds the newest ClaudeBridged release on GitHub (pre-releases included)
  2. Downloads the zip to %TEMP% and checks its SHA256 against GitHub's record
  3. Unpacks it to %LOCALAPPDATA%\ClaudeBridged-release\<version>
  4. Runs Install.cmd (per-user, no admin) and waits for it to finish

The hash check catches a damaged download. It does not protect against a
compromised repo, because the hash comes from the same release as the zip.
Read this file before piping anything to iex, including this one.
#>

& {
  $ErrorActionPreference = 'Stop'
  $ProgressPreference = 'SilentlyContinue'
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

  $banner = @"
 ██████╗ ██████╗ 
██╔════╝ ██╔══██╗
██║      ██████╔╝
██║      ██╔══██╗
╚██████╗ ██████╔╝
 ╚═════╝ ╚═════╝ 
"@
  Write-Host $banner -ForegroundColor Cyan
  Write-Host '  ClaudeBridged - Claude Code on free models' -ForegroundColor DarkCyan
  Write-Host "  github.com/Anish-132/ClaudecodeBridged`n" -ForegroundColor DarkGray

  $repo = 'Anish-132/ClaudecodeBridged'
  $hdr = @{ 'User-Agent' = 'ClaudeBridged-bootstrap' }
  try {
    Write-Host 'Looking up the newest release...' -ForegroundColor Cyan
    $rel = Invoke-RestMethod "https://api.github.com/repos/$repo/releases?per_page=10" -Headers $hdr |
      Where-Object { -not $_.draft } | Select-Object -First 1
    if (-not $rel) { throw 'No release found.' }
    $asset = $rel.assets | Where-Object { $_.name -like 'ClaudeBridged-*.zip' } | Select-Object -First 1
    if (-not $asset) { throw "Release $($rel.tag_name) has no zip attached." }

    $want = $null
    if ($asset.digest -match '^sha256:([0-9a-fA-F]{64})$') { $want = $Matches[1] }
    elseif ($rel.body -match 'SHA256:\s*([0-9a-fA-F]{64})') { $want = $Matches[1] }
    if (-not $want) { throw 'No SHA256 published for this release; refusing to install.' }

    $dl = Join-Path $env:TEMP 'claudebridged_download'
    New-Item -ItemType Directory -Path $dl -Force | Out-Null
    $zip = Join-Path $dl $asset.name
    Write-Host "Downloading $($asset.name) ($([math]::Round($asset.size/1MB)) MB)..." -ForegroundColor Cyan
    $ok = $false
    for ($i = 1; $i -le 5 -and -not $ok; $i++) {
      & curl.exe -L --fail --progress-bar -C - --speed-limit 20000 --speed-time 30 -o $zip $asset.browser_download_url
      if ($LASTEXITCODE -eq 0) { $ok = $true } else { Write-Host "Download interrupted (attempt $i of 5), resuming..." -ForegroundColor Yellow }
    }
    if (-not $ok) { throw 'Download failed after 5 attempts. Check your connection and run again.' }

    $got = (Get-FileHash $zip -Algorithm SHA256).Hash
    if ($got -ne $want.ToUpper()) { Remove-Item $dl -Recurse -Force; throw "SHA256 mismatch (expected $want, got $got). Download deleted." }
    Write-Host 'SHA256 matches.' -ForegroundColor Green

    if ($env:CCB_BOOTSTRAP_DRYRUN) { Write-Host "Dry run: stopping before install. Zip kept at $zip" -ForegroundColor Yellow; return }

    $dest = Join-Path $env:LOCALAPPDATA ('ClaudeBridged-release\' + $rel.tag_name)
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    Write-Host "Unpacking to $dest ..." -ForegroundColor Cyan
    Expand-Archive $zip $dest
    Remove-Item $dl -Recurse -Force -ErrorAction SilentlyContinue

    Write-Host 'Starting the installer...' -ForegroundColor Cyan
    Start-Process -FilePath (Join-Path $dest 'Install.cmd') -WorkingDirectory $dest -Wait
    Remove-Item $dest -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'Done.' -ForegroundColor Green
  } catch {
    Write-Host "ClaudeBridged bootstrap failed: $($_.Exception.Message)" -ForegroundColor Red
  }
}