# claude-auto.ps1
# Multi-provider auto-switching launcher for Claude Code
# Providers: OpenRouter (6 keys via LiteLLM bridge), NVIDIA NIM (1 key), Groq (1 key)

param(
    [switch]$Next,
    [switch]$Pick,
    [switch]$Health,
    [switch]$Auto,
    [switch]$Quick,
    [switch]$DryRun,
    [switch]$Resume,       # launch with --continue: pick up the most recent conversation in cwd
    [switch]$Fresh,        # -Auto: ignore the health-log skip cache, probe everything
    [switch]$Full,         # -Auto: disable early-stop, sweep the whole (pruned) pool
    [switch]$ResyncOnly,   # run probe + Set-Combo but exit BEFORE launching claude
    [int]$TimeoutSec = 45,
    [int]$SlowMs = 40000,
    [string]$Lane = "routing"  # lane declaration for multi-terminal coordination
)

# Import session registry for cross-terminal handshake
. (Join-Path $PSScriptRoot 'session_registry.ps1')

# Determine lane (auto-suggest if conflict)
$actualLane = Get-LaneSuggestion $Lane
if ($actualLane -ne $Lane) {
    Write-Host "[Handshake] Lane '$Lane' taken, assigned '$actualLane'" -ForegroundColor Yellow
}
$script:myLane = $actualLane

# Register with session registry (includes heartbeat)
Register-Session -Lane $script:myLane -Launcher "claude-auto.ps1" -Args $MyInvocation.BoundParameters.Keys
$global:sessionRegistered = $true
trap { Write-Host "claude-auto: $($_.Exception.Message)" -ForegroundColor Red; if ($global:sessionRegistered) { Unregister-Session }; exit 1 }

# ===== HARD RESET =====
function Invoke-HardReset {
    Write-Host "Cleaning up any existing LiteLLM processes..." -ForegroundColor DarkGray
    Get-Job | Stop-Job -ErrorAction SilentlyContinue
    Get-Job | Remove-Job -Force -ErrorAction SilentlyContinue

    Get-Process | Where-Object { $_.ProcessName -like "*python*" -or $_.ProcessName -like "*litellm*" } | ForEach-Object {
        try {
            $cmdLine = (Get-CimInstance Win32_Process -Filter "ProcessId = $($_.Id)" -ErrorAction SilentlyContinue).CommandLine
            if ($cmdLine -like "*litellm*") {
                Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
            }
        } catch {}
    }
    Start-Sleep -Seconds 2
}

# ===== BRIDGE HELPERS =====
function Test-BridgeUp {
    try {
        $r = Invoke-WebRequest -Uri 'http://127.0.0.1:4000/health/liveliness' -UseBasicParsing -TimeoutSec 2
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

function Ensure-Bridge {
    if (Test-BridgeUp) { return }
    Write-Host ">>> Bridge-backed combo selected but 127.0.0.1:4000 is down - booting cc-bridge ..." -ForegroundColor Yellow
    & (Join-Path $PSScriptRoot 'cc-bridge.ps1')
    if (-not (Test-BridgeUp)) {
        Write-Host ">>> Bridge failed to come up - aborting launch. Nothing else was changed." -ForegroundColor Red
        exit 1
    }
}

function Test-BridgePool($pool) {
    $inPool = @($pool | Where-Object { $_.BaseUrl -match '^http://(localhost|127\.0\.0\.1):' })
    if (-not $inPool.Count) { return ,$pool }
    if (Test-BridgeUp) { return ,$pool }
    Write-Host ("  bridge down: skipping {0} bridge-backed combo(s) - launch paths auto-boot it (.\\cc-bridge.ps1 to start manually)" -f $inPool.Count) -ForegroundColor Yellow
    return ,@($pool | Where-Object { $_.BaseUrl -notmatch '^http://(localhost|127\.0\.0\.1):' })
}

if ($Health -or ($Auto -and $DryRun)) {
    Write-Host "PROBE mode: skipping hard reset (probe leaves all processes untouched)." -ForegroundColor DarkGray
} elseif (-not $Auto -and -not $ResyncOnly) {
    Invoke-HardReset
}

$settingsPath = "$env:USERPROFILE\.claude\settings.json"
$stateFile = "$PSScriptRoot\.claude-auto-state"
$healthLogPath = "$PSScriptRoot\.claude-auto-health.jsonl"

function Get-KeyFor([string]$varName) {
    # Local Ollama is keyless: sentinel var maps to a dummy bearer (LiteLLM's
    # ollama_chat provider ignores it, but CC's request pipeline requires one).
    if ($varName -eq 'CC_LOCAL_KEYLESS') { return 'local-no-key' }
    return [Environment]::GetEnvironmentVariable($varName, 'User')
}

function Get-KeyTail([string]$k) {
    if ($k -and $k.Length -ge 30) { return $k.Substring($k.Length - 6) } else { return "??" }
}

# --- OpenRouter ---
$openrouterKeyVars = @(
    "CC_OPENROUTER_KEY_1",
    "CC_OPENROUTER_KEY_2",
    "CC_OPENROUTER_KEY_3",
    "CC_OPENROUTER_KEY_4",
    "CC_OPENROUTER_KEY_5",
    "CC_OPENROUTER_KEY_6"
)
$openrouterBaseUrl = "http://127.0.0.1:4000"
$openrouterModels = @(
    "nvidia/nemotron-3.5-lightning:free[1m]",
    "nvidia/nemotron-3-ultra-550b-a55b:free[1m]",
    "nvidia/nemotron-3.5-super-vl:free"
)
# Dropped 2026-09-18:
#   openrouter/free                          - aliases to openrouter/auto in litellm-config.yaml (paid/variable, not
#                                               free-locked); 4/6 keys quota-exhausted as of last health check
#   stealth/union-alpha                      - permanently retired by OpenRouter; testing window over, revealed as
#                                               unbiased/pareto (404 body confirms, not a transient outage)
#   z-ai/glm-5.2:free                        - genuinely removed from catalog (see cc-bridge.ps1 header comment);
#                                               never registered in litellm-config.yaml either, always 400s
#   microsoft/phi-3-medium-128k-instruct:free - 404/quota exhausted on all keys (removed 2026-09-22)
# Replacements added 2026-09-22:
#   nvidia/nemotron-3-ultra-550b-a55b:free[1m] - 1M context, flagship free model (registered in YAML)
#   openrouter/free now points to Nemotron Super [1m] via bridge
# Crouton Alpha (stealth/crouton-alpha[1m]) removed 2026-11-18:
#   died 2026-11-08 (MiniMax M3.1-Flash reveal).
#   See memory/keep-stealth-model-until-it-dies-2026-11.md for full context.
#   on 2026-10-19; OpenRouter 404s "no provider serves this model" (confirmed via
#   bridge 2026-11-07). The "openrouter/free" launcher alias now points at
#   stealth/crouton-alpha instead (see litellm-config.yaml / generator).

# --- NVIDIA NIM ---
$nvidiaKeyVar = "CC_NVIDIA_NIM_KEY"
$nvidiaModels = @(
    "nvidia-mistral-large",
    "nvidia-nemotron"
)
$nvidiaBaseUrl = "http://127.0.0.1:4000"

# --- Groq ---
$groqKeyVar = "CC_GROQ_KEY"
$groqModels = @(
    "groq-120b",
    "groq-20b"
)
$groqBaseUrl = "http://127.0.0.1:4000"

# --- Uno Router (free pool, all via bridge) ---
$unoKeyVar = "CC_UNOROUTER_KEY"
$unoModels = @(
    "uno-qwen397",
    "uno-glm53-flash",
    "uno-glm53",
    "uno-dsv4pro"
)
$unoBaseUrl = "http://127.0.0.1:4000"

# --- Local Ollama (tiny model, 8k ctx; needs Ollama running) ---
# No API key needed: Ollama serves locally without auth. KeyVar is a sentinel —
# Set-Combo/Probe-Combo treat an unset var as MISSING_KEY, so gate on the sentinel
# instead: the Local provider is keyless by design (see Get-KeyFor override below).
$localKeyVar = "CC_LOCAL_KEYLESS"
$localModels = @(
    "local-abl4b"
)
$localBaseUrl = "http://127.0.0.1:4000"
# Per-provider tier maps (clean model names)
$tierMaps = @{
    "OpenRouter" = @{
        "ANTHROPIC_DEFAULT_OPUS_MODEL"        = "nvidia/nemotron-3-ultra-550b-a55b:free[1m]"
        "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME"   = "Nemotron 3.5 Ultra 550B (OR replacement)"
        "ANTHROPIC_DEFAULT_SONNET_MODEL"      = "nvidia/nemotron-3.5-super-vl:free"
        "ANTHROPIC_DEFAULT_SONNET_MODEL_NAME" = "Nemotron 3.5 Super VL (OR)"
        "ANTHROPIC_DEFAULT_HAIKU_MODEL"       = "nvidia/nemotron-3.5-lightning:free"
        "ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME"  = "Nemotron 3.5 Lightning (OR)"
    }
    "NVIDIA" = @{
        "ANTHROPIC_DEFAULT_OPUS_MODEL"        = "nvidia-mistral-large"
        "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME"   = "Mistral Large 4 1T"
        "ANTHROPIC_DEFAULT_SONNET_MODEL"      = "nvidia-mistral-large"
        "ANTHROPIC_DEFAULT_SONNET_MODEL_NAME" = "Mistral Large 4 1T"
        "ANTHROPIC_DEFAULT_HAIKU_MODEL"       = "nvidia-nemotron"
        "ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME"  = "Nemotron Ultra 550B"
    }
    "Groq" = @{
        "ANTHROPIC_DEFAULT_OPUS_MODEL"        = "groq-120b"
        "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME"   = "GPT-OSS 120B"
        "ANTHROPIC_DEFAULT_SONNET_MODEL"      = "groq-20b"
        "ANTHROPIC_DEFAULT_SONNET_MODEL_NAME" = "GPT-OSS 20B"
        "ANTHROPIC_DEFAULT_HAIKU_MODEL"       = "groq-20b"
        "ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME"  = "GPT-OSS 20B"
    }
}

$tierMaps["Uno"] = @{
    "ANTHROPIC_DEFAULT_OPUS_MODEL"        = "uno-glm53"
    "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME"   = "GLM 5.3 (Uno)"
    "ANTHROPIC_DEFAULT_SONNET_MODEL"      = "uno-qwen397"
    "ANTHROPIC_DEFAULT_SONNET_MODEL_NAME" = "Qwen 3.5 397B (Uno)"
    "ANTHROPIC_DEFAULT_HAIKU_MODEL"       = "uno-glm53-flash"
    "ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME"  = "GLM 5.3 Flash (Uno)"
}
$tierMaps["Local"] = @{
    "ANTHROPIC_DEFAULT_OPUS_MODEL"        = "local-abl4b"
    "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME"   = "Qwen3 4B abliterated (local)"
    "ANTHROPIC_DEFAULT_SONNET_MODEL"      = "local-abl4b"
    "ANTHROPIC_DEFAULT_SONNET_MODEL_NAME" = "Qwen3 4B abliterated (local)"
    "ANTHROPIC_DEFAULT_HAIKU_MODEL"       = "local-abl4b"
    "ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME"  = "Qwen3 4B abliterated (local)"
}
# Build rotation pool using clean model names
$combos = @()
foreach ($keyVar in $openrouterKeyVars) {
    foreach ($model in $openrouterModels) {
        $others = [string[]]@($openrouterModels | Where-Object { $_ -ne $model })
        $combos += [PSCustomObject]@{
            Provider  = "OpenRouter"
            KeyVar    = $keyVar
            KeyTail   = (Get-KeyTail (Get-KeyFor $keyVar))
            Model     = $model
            BaseUrl   = $openrouterBaseUrl
            Fallbacks = $others
        }
    }
}
foreach ($model in $nvidiaModels) {
    $others = [string[]]@($nvidiaModels | Where-Object { $_ -ne $model })
    $combos += [PSCustomObject]@{
        Provider  = "NVIDIA"
        KeyVar    = $nvidiaKeyVar
        KeyTail   = (Get-KeyTail (Get-KeyFor $nvidiaKeyVar))
        Model     = $model
        BaseUrl   = $nvidiaBaseUrl
        Fallbacks = $others
    }
}
foreach ($model in $groqModels) {
    $others = [string[]]@($groqModels | Where-Object { $_ -ne $model })
    $combos += [PSCustomObject]@{
        Provider  = "Groq"
        KeyVar    = $groqKeyVar
        KeyTail   = (Get-KeyTail (Get-KeyFor $groqKeyVar))
        Model     = $model
        BaseUrl   = $groqBaseUrl
        Fallbacks = $others
    }
}

foreach ($model in $unoModels) {
    $others = [string[]]@($unoModels | Where-Object { $_ -ne $model })
    $combos += [PSCustomObject]@{
        Provider  = "Uno"
        KeyVar    = $unoKeyVar
        KeyTail   = (Get-KeyTail (Get-KeyFor $unoKeyVar))
        Model     = $model
        BaseUrl   = $unoBaseUrl
        Fallbacks = $others
    }
}
if ($true) {
    foreach ($model in $localModels) {
        $combos += [PSCustomObject]@{
            Provider  = "Local"
            KeyVar    = $localKeyVar
            KeyTail   = (Get-KeyTail (Get-KeyFor $localKeyVar))
            Model     = $model
            BaseUrl   = $localBaseUrl
            Fallbacks = [string[]]@()
        }
    }
}
# ===== Uno-Guard: keep Uno-backed combos out of sensitive working directories =====
# Uno routes through providers in the US, Russia and China. Override for one session: $env:CC_ALLOW_UNO = "1"
function Test-SensitiveDir([string]$dir) {
    $reasons = @()
    $denyFile = Join-Path $PSScriptRoot 'uno-deny-paths.txt'
    $fixed = @("C:\Users\<YOUR_USER>\secrets", "$env:USERPROFILE\.ssh", "$env:USERPROFILE\.aws", "$env:USERPROFILE\.gnupg")
    $extra = if (Test-Path $denyFile) { @(Get-Content $denyFile | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') }) } else { @() }
    foreach ($p in @($fixed + $extra)) {
        $p = $p.Trim().TrimEnd('\')
        if ($p -and ($dir -eq $p -or $dir -like ($p + '\*'))) { $reasons += "inside protected path $p" }
    }
    # find repo root (max 6 levels up); if none, only inspect the folder itself
    $root = $dir; $d = $dir
    for ($i = 0; $i -lt 6 -and $d; $i++) {
        if (Test-Path -LiteralPath (Join-Path $d '.git')) { $root = $d; break }
        $parent = Split-Path $d -Parent
        if (-not $parent -or $parent -eq $d) { break }
        $d = $parent
    }
    $names = @('.env', '.env.*', '*.pem', '*.key', '*.pfx', '*.p12', 'id_rsa*', 'id_ed25519*', 'credentials*', 'secrets*', '.npmrc', '.pypirc', '*.tfstate', '.netrc')
    foreach ($base in @($root, $dir) | Select-Object -Unique) {
        foreach ($n in $names) {
            $hit = Get-ChildItem -LiteralPath $base -Force -Filter $n -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { $reasons += "$($hit.Name) in $base" }
        }
    }
    return $reasons
}
if ($env:CC_ALLOW_UNO -eq '1') {
    Write-Host "[Uno-Guard] CC_ALLOW_UNO=1 - Uno combos allowed for this session." -ForegroundColor DarkYellow
} else {
    $unoWhy = @(Test-SensitiveDir (Get-Location).Path)
    if ($unoWhy.Count -gt 0) {
        $combos = @($combos | Where-Object { $_.Provider -ne 'Uno' })
        Write-Host "[Uno-Guard] Uno combos removed from pool for this directory:" -ForegroundColor Yellow
        $unoWhy | Select-Object -First 3 | ForEach-Object { Write-Host "            - $_" -ForegroundColor Yellow }
    }
}
# ===== PROBE MACHINERY =====
function Probe-Combo([object]$c, [int]$idx) {
    $key = Get-KeyFor $c.KeyVar
    if (-not $key) {
        return [PSCustomObject]@{ Combo = ($idx + 1); Provider = $c.Provider; Model = $c.Model; Key = "??"; Http = "-"; Ms = 0; Verdict = "MISSING_KEY"; Detail = ""; Ts = (Get-Date).ToString("o") }
    }
    $probeModel = $c.Model -replace '\[1m\]$',''
    $body = @{ model = $probeModel; max_tokens = 1; messages = @(@{ role = "user"; content = "ping" }) } | ConvertTo-Json -Depth 5
    $headers = @{ "Authorization" = "Bearer $key"; "anthropic-version" = "2023-06-01" }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $http = "-"; $verdict = ""; $detail = ""
    try {
        Invoke-WebRequest -Uri ($c.BaseUrl + "/v1/messages") -Method Post -Headers $headers -ContentType "application/json" -Body $body -TimeoutSec $script:TimeoutSec -UseBasicParsing | Out-Null
        $sw.Stop()
        $http = "200"
        if ($sw.ElapsedMilliseconds -le $script:SlowMs) { $verdict = "WORKING" } else { $verdict = "SLOW" }
    } catch {
        $sw.Stop()
        $sc = $null
        try {
            if ($_.Exception.Response) {
                $sc = [int]$_.Exception.Response.StatusCode
                $rs = $_.Exception.Response.GetResponseStream()
                if ($rs) { $raw = ([System.IO.StreamReader]::new($rs)).ReadToEnd(); if ($raw -match '"message"\s*:\s*"([^"]{0,160})') { $detail = $Matches[1] } }
            }
        } catch {}
        if ($sc) {
            $http = "$sc"
            $verdict = switch ($sc) {
                401 { "DEAD_KEY" }
                403 { "DEAD_KEY" }
                402 { "QUOTA_EXHAUSTED" }
                404 { "DEAD_MODEL" }
                429 { "RATE_LIMITED(alive)" }
                default { "HTTP_$sc" }
            }
        } elseif ($_.Exception.Message -match "timed out|timeout|aborted|canceled") { $verdict = "TIMEOUT" }
        else { $http = "ERR"; $verdict = "ENDPOINT_DOWN" }
    }
    $tail = Get-KeyTail $key
    if ($detail) {
        $detail = $detail.Replace($key, '<redacted>')
        if ($tail -ne '??') { $detail = $detail.Replace($tail, '<redacted>') }
    }
    return [PSCustomObject]@{ Combo = ($idx + 1); Provider = $c.Provider; Model = $c.Model; Key = $tail; Http = $http; Ms = $sw.ElapsedMilliseconds; Verdict = $verdict; Detail = $detail; Ts = (Get-Date).ToString("o") }
}

function Write-ProbeRow($row) {
    $color = "Red"
    if ($row.Verdict -eq "WORKING") { $color = "Green" }
    elseif ($row.Verdict -in @("SLOW", "RATE_LIMITED(alive)", "QUOTA_EXHAUSTED")) { $color = "Yellow" }
    Write-Host ("  [{0,2}] {1,-10} {2,-26} key ...{3}  HTTP {4,-5} {5,6}ms  {6}" -f $row.Combo, $row.Provider, $row.Model, $row.Key, $row.Http, $row.Ms, $row.Verdict) -ForegroundColor $color
    if ($row.Detail -and $row.Verdict -notin @("WORKING", "SLOW")) {
        Write-Host ("         -> " + $row.Detail) -ForegroundColor DarkGray
    }
}

function Write-HealthLog([string]$source, $rows) {
    try {
        if ((Test-Path $script:healthLogPath) -and ((Get-Item $script:healthLogPath).Length -gt 3MB)) {
            $keep = @(Get-Content $script:healthLogPath -Tail 2000 -ErrorAction Stop)
            Set-Content -Path $script:healthLogPath -Value $keep -ErrorAction Stop
        }
    } catch {}
    foreach ($r in $rows) {
        try {
            $pv = "$($r.Provider)"; if ($pv.Length -gt 20) { $pv = $pv.Substring(0, 20) }
            $mv = "$($r.Model)";    if ($mv.Length -gt 60) { $mv = $mv.Substring(0, 60) }
            $ts = "$($r.Ts)"
            if (-not $ts) { $ts = (Get-Date).ToString("o") }
            $d = "$($r.Detail)"
            if ($d.Length -gt 120) { $d = $d.Substring(0, 120) }
            if ($d.Length -gt 0) {
                $lc = [int][char]$d[$d.Length - 1]
                if ($lc -ge 0xD800 -and $lc -le 0xDBFF) { $d = $d.Substring(0, $d.Length - 1) }
            }
            $row = [ordered]@{
                v        = 1
                ts       = $ts
                src      = $source
                combo    = $r.Combo
                provider = $pv
                model    = $mv
                keyTail  = $r.Key
                http     = $r.Http
                ms       = $r.Ms
                verdict  = $r.Verdict
                detail   = $d
            }
            Add-Content -Path $script:healthLogPath -Value ($row | ConvertTo-Json -Compress) -Encoding UTF8 -ErrorAction Stop
        } catch {}
    }
}

function Invoke-ProbeSweep($pool, [int]$stopAfterAlive = 0, [int]$MaxParallel = 4) {
    $rows = @()
    $alive = 0
    $completed = 0

    for ($batchStart = 0; $batchStart -lt $pool.Count; $batchStart += $MaxParallel) {
        $batchEnd = [Math]::Min($batchStart + $MaxParallel, $pool.Count)
        $batchIndices = $batchStart..($batchEnd - 1)

        $jobs = @()
        foreach ($i in $batchIndices) {
            $combo = $pool[$i]
            $globalIdx = $combos.IndexOf($combo)
            $jobs += Start-Job -ScriptBlock {
                param($combo, $idx, $timeoutSec, $slowMs)
                function Get-KeyFor([string]$varName) { if ($varName -eq 'CC_LOCAL_KEYLESS') { return 'local-no-key' }; return [Environment]::GetEnvironmentVariable($varName, 'User') }
                function Get-KeyTail([string]$k) { if ($k -and $k.Length -ge 30) { return $k.Substring($k.Length - 6) } else { return "??" } }
                $key = Get-KeyFor $combo.KeyVar
                if (-not $key) {
                    return @{ Combo = $idx + 1; Provider = $combo.Provider; Model = $combo.Model; Key = "??"; Http = "-"; Ms = 0; Verdict = "MISSING_KEY"; Detail = ""; Ts = (Get-Date).ToString("o") }
                }
                $probeModel = $combo.Model -replace '\[1m\]$',''
                $body = @{ model = $probeModel; max_tokens = 1; messages = @(@{ role = "user"; content = "ping" }) } | ConvertTo-Json -Depth 5
                $headers = @{ "Authorization" = "Bearer $key"; "anthropic-version" = "2023-06-01" }
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $http = "-"; $verdict = ""; $detail = ""
                try {
                    Invoke-WebRequest -Uri ($combo.BaseUrl + "/v1/messages") -Method Post -Headers $headers -ContentType "application/json" -Body $body -TimeoutSec $timeoutSec -UseBasicParsing | Out-Null
                    $sw.Stop()
                    $http = "200"
                    if ($sw.ElapsedMilliseconds -le $slowMs) { $verdict = "WORKING" } else { $verdict = "SLOW" }
                } catch {
                    $sw.Stop()
                    $sc = $null
                    try {
                        if ($_.Exception.Response) {
                            $sc = [int]$_.Exception.Response.StatusCode
                            $rs = $_.Exception.Response.GetResponseStream()
                            if ($rs) { $raw = ([System.IO.StreamReader]::new($rs)).ReadToEnd(); if ($raw -match '"message"\s*:\s*"([^"]{0,160})') { $detail = $Matches[1] } }
                        }
                    } catch {}
                    if ($sc) {
                        $http = "$sc"
                        $verdict = switch ($sc) {
                            401 { "DEAD_KEY" }
                            403 { "DEAD_KEY" }
                            402 { "QUOTA_EXHAUSTED" }
                            404 { "DEAD_MODEL" }
                            429 { "RATE_LIMITED(alive)" }
                            default { "HTTP_$sc" }
                        }
                    } elseif ($_.Exception.Message -match "timed out|timeout|aborted|canceled") { $verdict = "TIMEOUT" }
                    else { $http = "ERR"; $verdict = "ENDPOINT_DOWN" }
                }
                $tail = Get-KeyTail $key
                if ($detail) {
                    $detail = $detail.Replace($key, '<redacted>')
                    if ($tail -ne '??') { $detail = $detail.Replace($tail, '<redacted>') }
                }
                return @{ Combo = $idx + 1; Provider = $combo.Provider; Model = $combo.Model; Key = $tail; Http = $http; Ms = $sw.ElapsedMilliseconds; Verdict = $verdict; Detail = $detail; Ts = (Get-Date).ToString("o") }
            } -ArgumentList $combo, $globalIdx, $script:TimeoutSec, $script:SlowMs
        }

        foreach ($job in $jobs) {
            $result = Receive-Job -Job $job -Wait
            $row = [PSCustomObject]$result
            $rows += $row
            Write-ProbeRow $row
            if ($row.Verdict -in @("WORKING", "SLOW", "RATE_LIMITED(alive)")) { $alive++ }
            $completed++

            if ($stopAfterAlive -gt 0 -and $alive -ge $stopAfterAlive -and $completed -lt $pool.Count) {
                Write-Host ("  ... early-stop: {0} alive found, {1} unprobed remain (-Full disables)" -f $alive, ($pool.Count - $completed)) -ForegroundColor DarkGray
                Get-Job | Remove-Job -Force -ErrorAction SilentlyContinue
                return ,@($rows)
            }
        }
        Get-Job | Remove-Job -Force -ErrorAction SilentlyContinue
    }
    return ,@($rows)
}

function Get-QuickPool {
    $seenKeys = @{}
    return @($combos | Where-Object { if (-not $seenKeys.ContainsKey($_.KeyVar)) { $seenKeys[$_.KeyVar] = $true; $true } else { $false } })
}

# ===== HEALTH CHECK MODE =====
if ($Health) {
    $pool = $combos
    if ($Quick) { $pool = @(Get-QuickPool) }
    $pool = Test-BridgePool $pool
    Write-Host "`n>>> HEALTH: probing $($pool.Count)/$($combos.Count) combos (slow-line $($SlowMs)ms, timeout ${TimeoutSec}s)...`n" -ForegroundColor Cyan
    $rows = Invoke-ProbeSweep $pool 0
    Write-HealthLog "health" $rows
    $working = @($rows | Where-Object { $_.Verdict -eq "WORKING" })
    $alive   = @($rows | Where-Object { $_.Verdict -in @("WORKING", "SLOW", "RATE_LIMITED(alive)") })
    Write-Host "`n>>> HEALTH SUMMARY: $($alive.Count)/$($rows.Count) alive ($($working.Count) fast) - nothing was switched" -ForegroundColor Cyan
    if ($working.Count) {
        $best = $working | Sort-Object Ms | Select-Object -First 1
        Write-Host (">>> Fastest working: combo #$($best.Combo) [$($best.Provider)] $($best.Model) at $([math]::Round($best.Ms / 1000.0, 1))s  -> launch on it: .\\claude-auto.ps1 -Auto") -ForegroundColor Green
    }
    exit 0
}

# ===== SET COMBO FUNCTION =====
function Set-Combo($combo) {
    $key = Get-KeyFor $combo.KeyVar
    if (-not $key) {
        Write-Host "`n>>> MISSING KEY: env var '$($combo.KeyVar)' is not set (User scope)." -ForegroundColor Red
        Write-Host ">>> Set it once with:  setx $($combo.KeyVar) `<key-value`>   (works in new terminals only)`n" -ForegroundColor Yellow
        return $false
    }
    # Keyless local combo: never persist a real token for it; write a placeholder
    # so settings.json stays valid, and skip the User-scope token write.
    $isKeyless = ($combo.KeyVar -eq 'CC_LOCAL_KEYLESS')

    if (-not $isKeyless) {
        $env:ANTHROPIC_AUTH_TOKEN = $key
        [Environment]::SetEnvironmentVariable('ANTHROPIC_AUTH_TOKEN', $key, 'User')
    } else {
        # placeholder only — never overwrite the User-scope token with a dummy
        $env:ANTHROPIC_AUTH_TOKEN = $key
    }

    try { $json = Get-Content $settingsPath -Raw | ConvertFrom-Json } catch { Write-Host "Invalid settings.json detected. Resetting..." -ForegroundColor Yellow; $json = $null }

    $json.env | Add-Member -NotePropertyName ANTHROPIC_AUTH_TOKEN -NotePropertyValue $key -Force
    $json.env | Add-Member -NotePropertyName ANTHROPIC_MODEL -NotePropertyValue $combo.Model -Force
    $json.env | Add-Member -NotePropertyName ANTHROPIC_BASE_URL -NotePropertyValue $combo.BaseUrl -Force

    $tierMap = $tierMaps[$combo.Provider]
    foreach ($k in $tierMap.Keys) {
        $json.env | Add-Member -NotePropertyName $k -NotePropertyValue $tierMap[$k] -Force
    }

    if ($json.PSObject.Properties["fallbackModel"]) {
        $json.fallbackModel = $combo.Fallbacks
    } else {
        $json | Add-Member -NotePropertyName fallbackModel -NotePropertyValue $combo.Fallbacks
    }

    $json | ConvertTo-Json -Depth 10 | Set-Content $settingsPath
    Write-Host "`n>>> [$($combo.Provider)] $($combo.Model)  |  key $($combo.KeyVar) (...$($combo.KeyTail))`n" -ForegroundColor Cyan
    return $true
}

# ===== LAUNCHER / AUTO-SELECTION LOGIC =====
$currentIndex = 0
if (Test-Path $stateFile) {
    $raw = Get-Content $stateFile -Raw
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        [int]::TryParse($raw.Trim(), [ref]$currentIndex) | Out-Null
    }
}

$targetCombo = $null

if ($Pick) {
    Write-Host "`nAvailable Combos:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $combos.Count; $i++) {
        $c = $combos[$i]
        $mark = if ($i -eq $currentIndex) { "*" } else { " " }
        Write-Host ("  {0} [{1,2}] {2,-10} {3,-30} key ...{4}" -f $mark, ($i + 1), $c.Provider, $c.Model, $c.KeyTail)
    }
    $sel = Read-Host "`nSelect combo number (1-$($combos.Count))"
   $selNum = 0
if ([int]::TryParse($sel, [ref]$selNum) -and $selNum -ge 1 -and $selNum -le $combos.count) {
        $currentIndex = $selNum - 1
        $targetCombo = $combos[$currentIndex]
    } else {
        Write-Host "Invalid selection. Exiting." -ForegroundColor Red
        exit 1
    }
} elseif ($Next) {
    $currentIndex = ($currentIndex + 1) % $combos.Count
    $targetCombo = $combos[$currentIndex]
} elseif ($Auto -or $ResyncOnly) {
    if ($ResyncOnly) { Ensure-Bridge }
    Write-Host "`n>>> AUTO: probing available pool for fastest responsive combo..." -ForegroundColor Cyan
    $pool = Test-BridgePool $combos
    $stopVal = if ($Full) { 0 } else { 4 }
$rows = Invoke-ProbeSweep $pool $stopVal
    Write-HealthLog "auto" $rows

    $working = @($rows | Where-Object { $_.Verdict -eq "WORKING" } | Sort-Object Ms)
    if ($working.Count -gt 0) {
        $bestRow = $working[0]
        $targetCombo = $combos[$bestRow.Combo - 1]
        $currentIndex = $bestRow.Combo - 1
    } else {
        $alive = @($rows | Where-Object { $_.Verdict -in @("SLOW", "RATE_LIMITED(alive)") })
        if ($alive.Count -gt 0) {
            $targetCombo = $combos[$alive[0].Combo - 1]
            $currentIndex = $alive[0].Combo - 1
        } else {
            Write-Host "`n>>> AUTO FAILED: No responsive endpoints found." -ForegroundColor Red
            exit 1
        }
    }

    if ($DryRun) {
        Write-Host "`n>>> DRY RUN: Would select combo #$($currentIndex + 1) [$($targetCombo.Provider)] $($targetCombo.Model)" -ForegroundColor Yellow
        Unregister-Session
        exit 0
    }
    Invoke-HardReset
} else {
    $targetCombo = $combos[$currentIndex]
}

if ($targetCombo.BaseUrl -match '^http://(localhost|127\.0\.0\.1):') {
    Ensure-Bridge
}

if (-not (Set-Combo $targetCombo)) {
    Unregister-Session
    exit 1
}

$currentIndex | Set-Content $stateFile

# Update session registry with current task
Set-SessionTask -Task "Running [$($targetCombo.Provider)] $($targetCombo.Model)" -Files @($settingsPath, $stateFile, $healthLogPath)

# ResyncOnly: probe + Set-Combo complete, exit without launching claude
if ($ResyncOnly) {
    Write-Host "`n>>> RESYNC ONLY: Combo switched to [$($targetCombo.Provider)] $($targetCombo.Model) -- NOT launching claude." -ForegroundColor Cyan
    Unregister-Session
    exit 0
}

$claudeArgs = @()
if ($Resume) { $claudeArgs += "--continue" }

# Safety: if no stdin (not a TTY) and no explicit args, don't spawn claude --print with nothing to print
# This prevents orphaned processes when run non-interactively
$isInteractive = [System.Console]::IsInputRedirected -eq $false
if (-not $isInteractive -and $claudeArgs.Count -eq 0) {
    Write-Host "`n>>> Non-interactive session with no args -- skipping claude launch to avoid orphaned process. Use -ResyncOnly for explicit resync, or provide --continue/--print with a prompt." -ForegroundColor Yellow
    Unregister-Session
    exit 0
}

Write-Host "Launching Claude Code..." -ForegroundColor Green
& claude @claudeArgs

# Normal exit after claude returns
Unregister-Session


