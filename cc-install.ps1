# cc-install.ps1 - per-user install into %LOCALAPPDATA%\ClaudeBridged (no admin). Windows PowerShell 5.1, ASCII only.
#   .\cc-install.ps1               install (run from the folder that holds the scripts)
#   .\cc-install.ps1 -Uninstall    remove it (asks whether to keep saved keys)
# Never edits ~/.claude/settings.json and never touches your PowerShell profile.
param([switch]$Uninstall, [switch]$SkipPath, [string]$RuntimeZip, [string]$Root = (Join-Path $env:LOCALAPPDATA 'ClaudeBridged'))
$ErrorActionPreference = 'Stop'
$enc = New-Object Text.UTF8Encoding($false)
$bin = Join-Path $Root 'bin'
$meta = Join-Path $Root 'data\install.json'

function Get-UserPath { [Environment]::GetEnvironmentVariable('Path','User') }
function Set-UserPath([string]$v) { [Environment]::SetEnvironmentVariable('Path', $v, 'User') }

if ($Uninstall) {
  if (-not (Test-Path $Root)) { 'Nothing to remove.'; return }
  $a = Read-Host "Remove ClaudeBridged from $Root ? (y/N)"
  if ($a -notmatch '^[yY]') { 'Cancelled.'; return }
  $keepKeys = (Read-Host 'Keep your saved (encrypted) keys? (Y/n)') -notmatch '^[nN]'
  $added = $false
  if (Test-Path $meta) { try { $added = [bool](([IO.File]::ReadAllText($meta) | ConvertFrom-Json).pathAdded) } catch { } }
  if ($added) {
    $parts = @((Get-UserPath) -split ';' | Where-Object { $_ -and ($_.TrimEnd('\') -ne $bin.TrimEnd('\')) })
    Set-UserPath ($parts -join ';')
    'Removed the cc folder from your user PATH.'
  }
  # a copy of this script runs from inside Root, so delete from a temp copy
  $tmp = Join-Path $env:TEMP ('ccb-rm-' + [guid]::NewGuid().ToString('N') + '.ps1')
  $rm = "Start-Sleep 2; Get-ChildItem -LiteralPath '$Root' -Force | Where-Object { `$true } | ForEach-Object { if ('$keepKeys' -eq 'True' -and `$_.Name -eq 'keys') { return }; Remove-Item -LiteralPath `$_.FullName -Recurse -Force -ErrorAction SilentlyContinue }; if ('$keepKeys' -ne 'True') { Remove-Item -LiteralPath '$Root' -Recurse -Force -ErrorAction SilentlyContinue }; Remove-Item -LiteralPath '$tmp' -Force -ErrorAction SilentlyContinue"
  [IO.File]::WriteAllText($tmp, $rm, $enc)
  Start-Process powershell -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$tmp) -WindowStyle Hidden
  "Uninstalled. Saved keys " + $(if ($keepKeys) { 'kept in ' + (Join-Path $Root 'keys') } else { 'deleted' }) + '. Your Claude Code settings were never changed.'
  return
}

# ---- checks
if ($PSVersionTable.PSVersion.Major -ne 5) { Write-Warning "Built and tested for Windows PowerShell 5.1 (you have $($PSVersionTable.PSVersion))." }
if ([Environment]::OSVersion.Version.Build -lt 17763) { throw 'Claude Code needs Windows 10 version 1809 or newer.' }
if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
  Write-Warning 'Claude Code (claude) was not found on PATH. Install it from the official Claude Code setup page, then run cc doctor.'
}
$need = 'cc.ps1','cc-run.ps1','cc-keys.ps1','cc-setup.ps1','cc-selftest.ps1','cc-install.ps1','keystore.ps1','pool.ps1','bridge_hooks.py'
foreach ($f in $need) { if (-not (Test-Path (Join-Path $PSScriptRoot $f))) { throw "Missing $f next to the installer." } }
if (-not (Test-Path (Join-Path $PSScriptRoot 'models.json'))) { throw 'Missing models.json next to the installer.' }

# ---- layout
foreach ($d in 'app','data','backups','logs','bin','keys') { New-Item -ItemType Directory (Join-Path $Root $d) -Force | Out-Null }
foreach ($f in $need) { Copy-Item (Join-Path $PSScriptRoot $f) (Join-Path $Root "app\$f") -Force }
$dm = Join-Path $Root 'data\models.json'
if (Test-Path $dm) { Copy-Item $dm (Join-Path $Root ('backups\models-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')) -Force }
Copy-Item (Join-Path $PSScriptRoot 'models.json') $dm -Force

# ---- bundled runtime (built by build-runtime.ps1)
if ($RuntimeZip) {
  if (-not (Test-Path $RuntimeZip)) { throw "RuntimeZip not found: $RuntimeZip" }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $py = Join-Path $Root 'python'
  if (Test-Path $py) { Remove-Item $py -Recurse -Force }
  Write-Host 'Unpacking the runtime (can take a minute) ...'
  [IO.Compression.ZipFile]::ExtractToDirectory((Resolve-Path $RuntimeZip).ProviderPath, $py)
}

# ---- shim (ASCII, CRLF)
$shim = "@echo off`r`nset `"CCB_HOME=%LOCALAPPDATA%\ClaudeBridged`"`r`npowershell -NoProfile -ExecutionPolicy Bypass -File `"%CCB_HOME%\app\cc.ps1`" %*`r`n"
[IO.File]::WriteAllText((Join-Path $bin 'cc.cmd'), $shim, [Text.Encoding]::ASCII)

# ---- PATH (user scope, only if missing)
$pathAdded = $false
if (-not $SkipPath) {
  $parts = @((Get-UserPath) -split ';' | Where-Object { $_ })
  if (-not ($parts | Where-Object { $_.TrimEnd('\') -eq $bin.TrimEnd('\') })) {
    Set-UserPath ((@($parts) + $bin) -join ';'); $pathAdded = $true
  }
}
[IO.File]::WriteAllText($meta, (@{ pathAdded = $pathAdded; installed = (Get-Date -Format 'yyyy-MM-dd'); root = $Root } | ConvertTo-Json), $enc)

if (-not (Test-Path (Join-Path $Root 'python\python.exe'))) {
  Write-Warning 'No runtime zip was given, so the bundled LiteLLM runtime was not installed. Run Install.cmd from the release folder, or pass -RuntimeZip.'
}
"Installed to $Root"
"Open a NEW terminal, then run:  cc setup   (first time)   or   cc help"
