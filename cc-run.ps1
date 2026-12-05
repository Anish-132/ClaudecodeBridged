# cc-run.ps1 - launcher v0 built on models.json + pool.ps1. Temporary mode: env vars only, own bridge, cleans up on exit.
# Windows PowerShell 5.1, ASCII only. Does not touch the live bridge (4000), live settings or keys on disk.
# Usage: .\cc-run.ps1              start Claude Code on the last (or first) combo
#        .\cc-run.ps1 -Pick        choose a combo from the list
#        .\cc-run.ps1 -Next        move to the next combo and start
#        .\cc-run.ps1 -List        show the pool and the key variable NAMES found (never values)
#        .\cc-run.ps1 -Keys 3      use up to 3 keys per provider (default 1)
#        .\cc-run.ps1 -Experimental   include experimental models
#        .\cc-run.ps1 -Stop        kill a bridge left over from a crash
param(
  [switch]$Pick, [switch]$Next, [switch]$List, [switch]$Stop, [switch]$Experimental,
  [int]$Keys = 1,
  [int]$Port = 4100,
  [string]$LitellmEnv = $(if ($env:CCB_HOME -and (Test-Path "$env:CCB_HOME\python\python.exe")) { "$env:CCB_HOME\python" } else { "$PSScriptRoot\python" }),
  [string]$Manifest = $(if ($env:CCB_HOME) { "$env:CCB_HOME\data\models.json" } else { "$PSScriptRoot\models.json" })
)
$ErrorActionPreference = 'Stop'
$enc = New-Object Text.UTF8Encoding($false)
$work = $(if ($env:CCB_HOME) { "$env:CCB_HOME\data" } else { "$PSScriptRoot\data" })
$prof = "$work\profile"
foreach ($d in $work,$prof) { New-Item -ItemType Directory $d -Force | Out-Null }
. "$PSScriptRoot\pool.ps1"
. "$PSScriptRoot\keystore.ps1"

function PortOpen([int]$p) {
  $c = New-Object Net.Sockets.TcpClient
  try { $c.Connect('127.0.0.1',$p); return $true } catch { return $false } finally { $c.Close() }
}
function Stop-Bridge([int]$procId) { if ($procId) { taskkill /PID $procId /T /F 2>$null | Out-Null } }

$pidFile = "$work\bridge.pid"
if ($Stop) {
  if (Test-Path $pidFile) { Stop-Bridge ([int](Get-Content $pidFile)); Remove-Item $pidFile -Force; 'bridge stopped' } else { 'no pid file' }
  return
}

# --- keys: variable NAMES only; values stay in the environment
$keyVars = @{}
$keyVars['nvidia'] = @(Load-StoreKeys 'nvidia')
if ($keyVars['nvidia'].Count -eq 0) { $keyVars['nvidia'] = @(Get-ChildItem Env: | Where-Object { $_.Name -match '^CC_NVIDIA' } | Sort-Object Name | ForEach-Object { $_.Name }) }
$keyVars['openrouter'] = @(Load-StoreKeys 'openrouter')
if ($keyVars['openrouter'].Count -eq 0) { $keyVars['openrouter'] = @(Get-ChildItem Env: | Where-Object { $_.Name -match '^CC_OPENROUTER' } | Sort-Object Name | ForEach-Object { $_.Name }) }
$prov = @{
  nvidia     = @{ prefix = 'nvidia_nim/'; base = 'https://integrate.api.nvidia.com/v1' }
  openrouter = @{ prefix = 'openrouter/'; base = $null }
}
$man = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Manifest).ProviderPath) | ConvertFrom-Json
$poolArgs = @{ ManifestPath = $Manifest; Keys = $keyVars; KeysPerProvider = @{ nvidia = $Keys; openrouter = $Keys } }
if ($Experimental) { $poolArgs['IncludeExperimental'] = $true }
$raw = @(Get-Pool @poolArgs)
if ($raw.Count -eq 0) { throw 'No models are ready: no provider keys are saved yet. Run: cc setup' }

# alias per combo: model id for the first key, id--k2, id--k3 ... for more keys
$seen = @{}
$pool = @()
foreach ($c in $raw) {
  $n = 1 + [int]$seen[$c.Model]; $seen[$c.Model] = $n
  $alias = if ($n -eq 1) { $c.Model } else { "$($c.Model)--k$n" }
  $mod = $man.models | Where-Object { $_.id -eq $c.Model } | Select-Object -First 1
  $pool += [pscustomobject]@{ Alias = $alias; Model = $mod; Provider = $c.Provider; KeyVar = $c.Key }
}

if ($List) {
  'Key variables found (names only):'
  foreach ($k in $keyVars.Keys) { "  {0}: {1}" -f $k, $(if ($keyVars[$k].Count) { $keyVars[$k] -join ', ' } else { '(none)' }) }
  ''
  for ($i = 0; $i -lt $pool.Count; $i++) {
    "  [{0,2}] {1,-34} {2,-11} {3}" -f ($i + 1), $pool[$i].Alias, $pool[$i].Provider, $pool[$i].Model.status
  }
  return
}

# --- choose combo
$stateFile = "$work\state.json"
$last = $null
if (Test-Path $stateFile) { try { $last = ([IO.File]::ReadAllText($stateFile) | ConvertFrom-Json).last } catch { $last = $null } }
$idx = 0
if ($last) { for ($i = 0; $i -lt $pool.Count; $i++) { if ($pool[$i].Alias -eq $last) { $idx = $i } } }
if ($Next) { $idx = ($idx + 1) % $pool.Count }
if ($Pick) {
  for ($i = 0; $i -lt $pool.Count; $i++) {
    "  {0}[{1,2}] {2,-34} {3}" -f $(if ($i -eq $idx) { '*' } else { ' ' }), ($i + 1), $pool[$i].Alias, $pool[$i].Provider
  }
  $sel = Read-Host "Select combo number (1-$($pool.Count))"
  if ($sel -match '^\d+$' -and [int]$sel -ge 1 -and [int]$sel -le $pool.Count) { $idx = [int]$sel - 1 } else { throw 'That number is not in the list. Run cc pick and type one of the numbers shown.' }
}
$combo = $pool[$idx]
[IO.File]::WriteAllText($stateFile, (@{ last = $combo.Alias } | ConvertTo-Json), $enc)

# --- bridge config for the whole pool
if (PortOpen $Port) { throw "Port $Port is already in use, probably by a bridge left over from a crash. Run: cc bridge stop   then try again." }
$yaml = "model_list:`n"
foreach ($c in $pool) {
  $p = $prov[$c.Provider]
  $yaml += "  - model_name: $($c.Alias)`n    litellm_params:`n      model: $($p.prefix)$($c.Model.upstream)`n      api_key: os.environ/$($c.KeyVar)`n"
  if ($p.base) { $yaml += "      api_base: $($p.base)`n" }
}
$yaml += "litellm_settings:`n  drop_params: true`n"; if (Test-Path "$PSScriptRoot\bridge_hooks.py") { Copy-Item "$PSScriptRoot\bridge_hooks.py" "$work\bridge_hooks.py" -Force; $hookOk = $true; if (Test-Path "$LitellmEnv\python.exe") { try { & "$LitellmEnv\python.exe" -s -m py_compile "$work\bridge_hooks.py" 2>$null; if ($LASTEXITCODE -ne 0) { $hookOk = $false } } catch { $hookOk = $false } }; if ($hookOk) { $yaml += "  callbacks: bridge_hooks.proxy_handler_instance`n" } else { Write-Host "bridge_hooks.py failed to compile; starting without the error hook." -ForegroundColor Yellow } }
$cfg = "$work\run-litellm.yaml"
[IO.File]::WriteAllText($cfg, $yaml, $enc)
$pre = @()
if (Test-Path "$LitellmEnv\python.exe") { $exe = "$LitellmEnv\python.exe"; $pre = @('-s','-m','litellm.proxy.proxy_cli') } else { $exe = "$LitellmEnv\Scripts\litellm.exe" }
if (-not (Test-Path $exe)) { throw "The LiteLLM runtime is missing ($exe). Run the installer again, then check with: cc doctor" }



$names = 'CLAUDE_CONFIG_DIR','ANTHROPIC_BASE_URL','ANTHROPIC_AUTH_TOKEN','ANTHROPIC_MODEL','CLAUDE_CODE_MAX_CONTEXT_TOKENS','CLAUDE_CODE_MAX_OUTPUT_TOKENS'
$saved = @{}
foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n,'Process') }
$bridge = $null
try {
# keep previous bridge logs (last 6 sessions) so a past failure can still be inspected
try { $ts = Get-Date -Format "MMdd-HHmmss"; foreach ($n in "run-bridge.log","run-bridge.err.log") { if (Test-Path "$work\$n") { Move-Item "$work\$n" ("$work\run-bridge-$ts." + ($n -replace "^run-bridge\.","")) -Force } }; Get-ChildItem "$work\run-bridge-*" | Sort-Object LastWriteTime -Descending | Select-Object -Skip 12 | Remove-Item -Force } catch {}
  $bridge = Start-Process $exe -ArgumentList ($pre + @('--config',$cfg,'--host','127.0.0.1','--port',"$Port")) -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput "$work\run-bridge.log" -RedirectStandardError "$work\run-bridge.err.log"
  [IO.File]::WriteAllText($pidFile, "$($bridge.Id)", $enc)
  "Starting bridge on 127.0.0.1:$Port ($($pool.Count) combos) ..."
  $up = $false
  for ($i = 0; $i -lt 60; $i++) { if (PortOpen $Port) { $up = $true; break }; Start-Sleep 2 }
  if (-not $up) { throw "The local bridge did not start in time. Try again. If it keeps failing run: cc bridge stop   then: cc doctor. Details: $work\run-bridge.err.log" }

  $env:CLAUDE_CONFIG_DIR = $prof
  $env:ANTHROPIC_BASE_URL = "http://127.0.0.1:$Port"
  $env:ANTHROPIC_AUTH_TOKEN = ([guid]::NewGuid().ToString('N'))
  $env:ANTHROPIC_MODEL = $combo.Alias
  $env:CLAUDE_CODE_MAX_OUTPUT_TOKENS = "$($combo.Model.max_output)"
  $env:CLAUDE_CODE_MAX_CONTEXT_TOKENS = "$([int]$combo.Model.context - [int]$combo.Model.max_output)"
  "Model: $($combo.Alias)  ($($combo.Provider)). Free models are weaker than Claude; replies can take a few seconds to half a minute."
  if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { throw 'Claude Code is not installed or not on PATH. Install it from Anthropic''s official setup page, then open a NEW terminal and run: cc doctor' }
  & claude
}
finally {
  Stop-Bridge $(if ($bridge) { $bridge.Id } else { 0 })
  Clear-StoreKeys
  Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
  foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
}
