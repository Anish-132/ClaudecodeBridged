# cc-selftest.ps1 - qualify each model in models.json with a REAL claude -p "say hi" (cold + warm).
# Own bridge on a spare port (default 4100). Does not touch the live bridge, live settings or keys on disk.
# Windows PowerShell 5.1, ASCII only.
# Usage: .\cc-selftest.ps1                 (test every model that has a key, write results to models.json)
#        .\cc-selftest.ps1 -Only nvidia-nemotron -NoWrite
param(
  [string]$Manifest = $(if ($env:CCB_HOME) { "$env:CCB_HOME\data\models.json" } else { "$PSScriptRoot\models.json" }),
  [string]$LitellmEnv = $(if ($env:CCB_HOME -and (Test-Path "$env:CCB_HOME\python\python.exe")) { "$env:CCB_HOME\python" } else { "$PSScriptRoot\python" }),
  [int]$Port = 4100,
  [int]$TimeoutSec = 90,
  [string[]]$Only = @(),
  [switch]$NoWrite
)
$ErrorActionPreference = 'Stop'
$enc = New-Object Text.UTF8Encoding($false)
$work = $(if ($env:CCB_HOME) { "$env:CCB_HOME\data" } else { "$PSScriptRoot\data" })
$prof = "$work\selftest-profile"
$proj = "$work\selftest-proj"
foreach ($d in $work,$prof,$proj) { New-Item -ItemType Directory $d -Force | Out-Null }

function Redact([string]$s) {
  if (-not $s) { return '' }
  $s = [regex]::Replace($s,'org_[A-Za-z0-9]+','org_***')
  $s = [regex]::Replace($s,'(sk-|nvapi-|gsk_)[A-Za-z0-9_\-]{6,}','$1***')
  $s = [regex]::Replace($s,'[A-Za-z0-9_\-]{32,}','***')
  $s
}
function PortOpen([int]$p) {
  $c = New-Object Net.Sockets.TcpClient
  try { $c.Connect('127.0.0.1',$p); return $true } catch { return $false } finally { $c.Close() }
}
function Run-Claude([string]$cliArgs,[string]$outFile,[string]$errFile) {
  Remove-Item $outFile,$errFile -ErrorAction SilentlyContinue
  $cmd = '/c claude ' + $cliArgs + ' > "' + $outFile + '" 2> "' + $errFile + '"'
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $p = Start-Process cmd -ArgumentList $cmd -PassThru -WindowStyle Hidden -WorkingDirectory $proj
  $done = $p.WaitForExit($TimeoutSec * 1000)
  if (-not $done) { taskkill /PID $p.Id /T /F | Out-Null }
  [pscustomobject]@{ Secs = [math]::Round($sw.Elapsed.TotalSeconds,1); TimedOut = (-not $done) }
}
function Read-Result([string]$f) {
  if (-not (Test-Path $f)) { return $null }
  $raw = [IO.File]::ReadAllText($f)
  if (-not $raw.Trim()) { return $null }
  try { return ($raw | ConvertFrom-Json) } catch { return $null }
}
function Passed($j) {
  return ($j -and (-not $j.is_error) -and $j.result -and ([string]$j.result).Trim().Length -gt 0)
}

if (-not (Test-Path $Manifest)) { throw "Manifest not found: $Manifest" }
$m = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Manifest).ProviderPath) | ConvertFrom-Json
if ($m.schema -ne 1) { throw "Unsupported manifest schema: $($m.schema)" }

# built-in provider table (not read from the manifest on purpose)
. "$PSScriptRoot\keystore.ps1"
$sn = @(Load-StoreKeys 'nvidia'); $so = @(Load-StoreKeys 'openrouter')
$orVar = Get-ChildItem Env: | Where-Object { $_.Name -match '^CC_OPENROUTER' } | Sort-Object Name | Select-Object -First 1
$prov = @{
  nvidia     = @{ prefix = 'nvidia_nim/'; base = 'https://integrate.api.nvidia.com/v1'; var = $(if ($sn.Count) { $sn[0] } else { 'CC_NVIDIA_NIM_KEY' }) }
  openrouter = @{ prefix = 'openrouter/'; base = $null; var = $(if ($so.Count) { $so[0] } elseif ($orVar) { $orVar.Name } else { $null }) }
}

$todo = @()
foreach ($mod in ($m.models | Sort-Object priority)) {
  if ($Only.Count -gt 0 -and ($Only -notcontains $mod.id)) { continue }
  if ($mod.status -eq 'dead') { continue }
  $p = $prov[$mod.provider]
  if (-not $p -or -not $p.var -or -not [Environment]::GetEnvironmentVariable($p.var)) {
    "SKIP  {0}: no key found for provider {1}" -f $mod.id, $mod.provider
    continue
  }
  $todo += $mod
}
if ($todo.Count -eq 0) { throw 'Nothing to test.' }
if (PortOpen $Port) { throw "Port $Port is already in use. Pass -Port <free port>." }

# litellm config generated from the manifest
$yaml = "model_list:`n"
foreach ($mod in $todo) {
  $p = $prov[$mod.provider]
  $yaml += "  - model_name: $($mod.id)`n    litellm_params:`n      model: $($p.prefix)$($mod.upstream)`n      api_key: os.environ/$($p.var)`n"
  if ($p.base) { $yaml += "      api_base: $($p.base)`n" }
}
$yaml += "litellm_settings:`n  drop_params: true`n"; if (Test-Path "$PSScriptRoot\bridge_hooks.py") { Copy-Item "$PSScriptRoot\bridge_hooks.py" "$work\bridge_hooks.py" -Force; $hookOk = $true; if (Test-Path "$LitellmEnv\python.exe") { try { & "$LitellmEnv\python.exe" -s -m py_compile "$work\bridge_hooks.py" 2>$null; if ($LASTEXITCODE -ne 0) { $hookOk = $false } } catch { $hookOk = $false } }; if ($hookOk) { $yaml += "  callbacks: bridge_hooks.proxy_handler_instance`n" } else { Write-Host "bridge_hooks.py failed to compile; starting without the error hook." -ForegroundColor Yellow } }
$cfg = "$work\selftest-litellm.yaml"
[IO.File]::WriteAllText($cfg, $yaml, $enc)

$pre = @()
if (Test-Path "$LitellmEnv\python.exe") { $exe = "$LitellmEnv\python.exe"; $pre = @('-s','-m','litellm.proxy.proxy_cli') } else { $exe = "$LitellmEnv\Scripts\litellm.exe" }
if (-not (Test-Path $exe)) { throw "LiteLLM runtime not found at $exe (pass -LitellmEnv)." }

$saved = @{}
$names = 'CLAUDE_CONFIG_DIR','ANTHROPIC_BASE_URL','ANTHROPIC_AUTH_TOKEN','ANTHROPIC_MODEL','CLAUDE_CODE_MAX_CONTEXT_TOKENS','CLAUDE_CODE_MAX_OUTPUT_TOKENS'
foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n,'Process') }

[IO.File]::WriteAllText("$proj\probe.txt", 'pineapple-42', $enc)
$bridge = $null
$results = @()
try {
  $bridge = Start-Process $exe -ArgumentList ($pre + @('--config',$cfg,'--host','127.0.0.1','--port',"$Port")) -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput "$work\selftest-bridge.log" -RedirectStandardError "$work\selftest-bridge.err.log"
  "Bridge booting on 127.0.0.1:$Port ..."
  $up = $false
  for ($i = 0; $i -lt 60; $i++) { if (PortOpen $Port) { $up = $true; break }; Start-Sleep 2 }
  if (-not $up) { throw "Bridge did not come up in 120 s. See $work\selftest-bridge.err.log" }
  "Bridge up."

  $env:CLAUDE_CONFIG_DIR = $prof
  $env:ANTHROPIC_BASE_URL = "http://127.0.0.1:$Port"
  $env:ANTHROPIC_AUTH_TOKEN = ([guid]::NewGuid().ToString('N'))

  foreach ($mod in $todo) {
    $env:ANTHROPIC_MODEL = $mod.id
    $env:CLAUDE_CODE_MAX_OUTPUT_TOKENS = "$($mod.max_output)"
    $env:CLAUDE_CODE_MAX_CONTEXT_TOKENS = "$([int]$mod.context - [int]$mod.max_output)"
    $of = "$work\st-out.json"; $ef = "$work\st-err.txt"
    "--- $($mod.id)"
    $r1 = Run-Claude '-p "say hi" --output-format json' $of $ef
    $j1 = Read-Result $of
    $ok1 = Passed $j1
    "  cold: {0}s  {1}" -f $r1.Secs, $(if ($ok1) { 'reply' } elseif ($r1.TimedOut) { 'TIMEOUT' } else { 'EMPTY/ERROR' })
    $ok2 = $false; $r2 = $null
    if ($ok1) {
      $r2 = Run-Claude '-p "say hi" --output-format json' $of $ef
      $ok2 = Passed (Read-Result $of)
      "  warm: {0}s  {1}" -f $r2.Secs, $(if ($ok2) { 'reply' } elseif ($r2.TimedOut) { 'TIMEOUT' } else { 'EMPTY/ERROR' })
    }
    $okT = $false
    if ($ok1 -and $ok2) {
      $rt = Run-Claude '-p "Read the file probe.txt and reply with only the word inside it." --output-format json --allowedTools Read' $of $ef
      $jt = Read-Result $of
      $okT = ((Passed $jt) -and ([string]$jt.result -match 'pineapple-42'))
      "  tools: {0}s  {1}" -f $rt.Secs, $(if ($okT) { 'file read OK' } elseif ($rt.TimedOut) { 'TIMEOUT' } else { 'FAILED (no tool use or wrong answer)' })
    }
    $err = ''
    if (-not ($ok1 -and $ok2)) {
      $df = "$work\st-dbg.out"; $dfe = "$work\st-dbg.err"
      [void](Run-Claude '-p "say hi" --debug' $df $dfe)
      $lines = @()
      foreach ($f in $df,$dfe) { if (Test-Path $f) { $lines += Select-String -Path $f -Pattern 'API Error|Request rejected|RateLimit|rate limit|too large|401|403|404|413|429|503' | Select-Object -First 2 | ForEach-Object { $_.Line } } }
      if ($j1 -and $j1.is_error -and $j1.result) { $lines += [string]$j1.result }
      $err = Redact(($lines | Select-Object -First 3) -join ' | ')
      if ($err.Length -gt 220) { $err = $err.Substring(0,220) }
      if (-not $err) { $err = 'empty reply, no error text captured' }
      "  error: $err"
    }
    $results += [pscustomobject]@{ Id = $mod.id; Pass = ($ok1 -and $ok2); Tools = $okT; Cold = $r1.Secs; Warm = $(if ($r2) { $r2.Secs } else { $null }); Err = $err }
  }
}
finally {
  if ($bridge) { taskkill /PID $bridge.Id /T /F 2>$null | Out-Null }
  Clear-StoreKeys
  foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
}

""
$results | Format-Table Id,Pass,Tools,Cold,Warm -AutoSize

if (-not $NoWrite -and $results.Count -gt 0) {
  Copy-Item $Manifest "$Manifest.bak" -Force
  $today = Get-Date -Format 'yyyy-MM-dd'
  foreach ($r in $results) {
    $mod = $m.models | Where-Object { $_.id -eq $r.Id } | Select-Object -First 1
    if ($r.Pass) {
      if ($r.Tools) { $mod.status = 'working'; $mod.tools = $true } else { $mod.status = 'chat-only'; $mod.tools = $false }
      $mod.tested = $today
      $mod | Add-Member -NotePropertyName cold_s -NotePropertyValue $r.Cold -Force
      $mod | Add-Member -NotePropertyName warm_s -NotePropertyValue $r.Warm -Force
      $mod.notes = $(if ($r.Tools) { "selftest passed (hi + tool read) $today" } else { "selftest: hi passed, tool read FAILED $today" })
    } else {
      if ($mod.status -eq 'working') { $mod.status = 'experimental' }
      $mod.tested = $today
      $mod.notes = "selftest FAILED ${today}: " + $r.Err
    }
  }
  $json = $m | ConvertTo-Json -Depth 6
  [IO.File]::WriteAllText((Resolve-Path -LiteralPath $Manifest).ProviderPath, $json, $enc)
  "models.json updated (backup: models.json.bak)"
}
