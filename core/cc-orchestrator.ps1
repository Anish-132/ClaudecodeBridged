# cc-orchestrator.ps1
# Autonomous meta-launcher for the entire free-routing stack.
# One entry point: health, auto-launch, overnight watch, analytics, snapshots, bridge.
#
# WHY: The stack grew 7 scripts (claude-auto, cc-doctor, cc-trend, cc-nightly,
# cc-snapshot, cc-bridge, cc-local, claude-hp). Operators had to remember which
# to run when. This consolidates into a single verb-oriented CLI with smart
# defaults, so "I want to use Claude Code" becomes one command that does the
# right thing: probes, picks, bridges, launches, and schedules the nightly watch.

param(
    [ValidateSet('health', 'auto', 'launch', 'watch', 'trend', 'snapshot', 'bridge', 'doctor', 'register-all', 'unregister-all')]
    [string]$Action = 'auto',           # default: probe pool, pick best, launch
    [switch]$Quick,                     # health/auto: one probe per unique key
    [switch]$Full,                      # auto: sweep whole pool (no early-stop)
    [switch]$Fresh,                     # auto: ignore skip cache
    [switch]$DryRun,                    # auto: show pick, don't launch
    [switch]$Resume,                    # launch: --continue on HP/ASUS
    [switch]$HP,                        # launch on HP sandbox via SSH
    [string]$Model = "",                # override model
    [string]$Provider = "",             # override provider
    [int]$Days = 7,                     # trend: lookback window
    [int]$Combo = 0,                    # trend: single combo
    [switch]$Register,                  # watch/snapshot: register scheduled task
    [switch]$Unregister,                # watch/snapshot: unregister scheduled task
    [switch]$Status,                    # watch/snapshot: show task status
    [switch]$RunNow,                    # watch: run immediately (bypass Claude-running check)
    [switch]$TestToast,                 # watch: test notification toast
    [switch]$Probe,                     # doctor: add live probe of current combo
    [switch]$Verify,                    # bridge: end-to-end test
    [switch]$Stop,                      # bridge: kill proxy
    [int]$Port = 4000,                  # bridge: port
    [switch]$List,                      # snapshot: list existing
    [switch]$NoWait,                    # auto/launch: don't wait for bridge (assume up)
    [switch]$Verbose                    # debug output
)

$root = Split-Path $PSScriptRoot
$core = $PSScriptRoot

# ---- Shared helpers ---------------------------------------------------------
function Write-Log([string]$msg, [string]$level = 'INFO') {
    $color = switch ($level) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'ERR' { 'Red' } 'DBG' { 'DarkGray' } default { 'Cyan' } }
    Write-Host "[$level] $msg" -ForegroundColor $color
}

function Test-BridgeUp {
    try { (Invoke-WebRequest -Uri "http://127.0.0.1:$Port/health/liveliness" -UseBasicParsing -TimeoutSec 2).StatusCode -eq 200 } catch { $false }
}

function Ensure-Bridge {
    if (Test-BridgeUp) { return $true }
    Write-Log "Bridge down - starting cc-bridge..." 'WARN'
    $result = & "$core\cc-bridge.ps1" -Port $Port
    if (-not (Test-BridgeUp)) { Write-Log "Bridge failed to start" 'ERR'; return $false }
    return $true
}

function Get-ProviderConfig {
    # Single source of truth for all provider data
    @{
        OpenRouter = @{
            KeyVars   = @("CC_OPENROUTER_KEY_1","CC_OPENROUTER_KEY_2","CC_OPENROUTER_KEY_3","CC_OPENROUTER_KEY_4","CC_OPENROUTER_KEY_5","CC_OPENROUTER_KEY_6")
            Models    = @("nvidia/nemotron-3.5-lightning:free[1m]","nvidia/nemotron-3-ultra-550b-a55b:free[1m]","nvidia/nemotron-3.5-super-vl:free")
            BaseUrl   = "http://127.0.0.1:4000"
            TierMap   = @{
                ANTHROPIC_DEFAULT_OPUS_MODEL        = "nvidia/nemotron-3-ultra-550b-a55b:free"
                ANTHROPIC_DEFAULT_OPUS_MODEL_NAME   = "Nemotron Ultra 550B (OR)"
                ANTHROPIC_DEFAULT_SONNET_MODEL      = "nvidia/nemotron-3.5-super-vl:free"
                ANTHROPIC_DEFAULT_SONNET_MODEL_NAME = "Nemotron 3.5 Super VL (OR)"
                ANTHROPIC_DEFAULT_HAIKU_MODEL       = "nvidia/nemotron-3.5-lightning:free"
                ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME  = "Nemotron 3.5 Lightning (OR)"
            }
        }
        NVIDIA = @{
            KeyVars = @("CC_NVIDIA_NIM_KEY")
            Models  = @("nvidia-mistral-large","nvidia-nemotron")
            BaseUrl = "http://127.0.0.1:4000"
            TierMap = @{
                ANTHROPIC_DEFAULT_OPUS_MODEL        = "nvidia-mistral-large"
                ANTHROPIC_DEFAULT_OPUS_MODEL_NAME   = "Mistral Large 4 1T"
                ANTHROPIC_DEFAULT_SONNET_MODEL      = "nvidia-mistral-large"
                ANTHROPIC_DEFAULT_SONNET_MODEL_NAME = "Mistral Large 4 1T"
                ANTHROPIC_DEFAULT_HAIKU_MODEL       = "nvidia-nemotron"
                ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME  = "Nemotron Ultra 550B"
            }
        }
        Groq = @{
            KeyVars = @("CC_GROQ_KEY")
            Models  = @("groq-120b","groq-20b")
            BaseUrl = "http://127.0.0.1:4000"
            TierMap = @{
                ANTHROPIC_DEFAULT_OPUS_MODEL        = "groq-120b"
                ANTHROPIC_DEFAULT_OPUS_MODEL_NAME   = "GPT-OSS 120B"
                ANTHROPIC_DEFAULT_SONNET_MODEL      = "groq-20b"
                ANTHROPIC_DEFAULT_SONNET_MODEL_NAME = "GPT-OSS 20B"
                ANTHROPIC_DEFAULT_HAIKU_MODEL       = "groq-20b"
                ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME  = "GPT-OSS 20B"
            }
        }
        Uno = @{
            KeyVars = @("CC_UNOROUTER_KEY")
            Models  = @("uno-qwen397","uno-glm53-flash","uno-glm53","uno-dsv4pro")
            BaseUrl = "http://127.0.0.1:4000"
            TierMap = @{
                ANTHROPIC_DEFAULT_OPUS_MODEL        = "uno-glm53"
                ANTHROPIC_DEFAULT_OPUS_MODEL_NAME   = "GLM 5.3 (Uno)"
                ANTHROPIC_DEFAULT_SONNET_MODEL      = "uno-qwen397"
                ANTHROPIC_DEFAULT_SONNET_MODEL_NAME = "Qwen 39 7B (Uno)"
                ANTHROPIC_DEFAULT_HAIKU_MODEL       = "uno-glm53-flash"
                ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME  = "GLM 5.3 Flash (Uno)"
            }
        }
        Local = @{
            KeyVars = @()
            Models  = @("local-abl4b")
            BaseUrl = "http://127.0.0.1:4000"
            TierMap = @{
                ANTHROPIC_DEFAULT_OPUS_MODEL        = "local-abl4b"
                ANTHROPIC_DEFAULT_OPUS_MODEL_NAME   = "Qwen3 4B abliterated (local)"
                ANTHROPIC_DEFAULT_SONNET_MODEL      = "local-abl4b"
                ANTHROPIC_DEFAULT_SONNET_MODEL_NAME = "Qwen3 4B abliterated (local)"
                ANTHROPIC_DEFAULT_HAIKU_MODEL       = "local-abl4b"
                ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME  = "Qwen3 4B abliterated (local)"
            }
        }
    }
}

function Build-ComboPool {
    $cfg = Get-ProviderConfig
    $combos = [System.Collections.Generic.List[psobject]]::new()
    $idx = 0
    foreach ($provName in $cfg.Keys) {
        $pc = $cfg[$provName]
        $validKeys = @($pc.KeyVars | Where-Object { $provName -eq 'Local' -or [Environment]::GetEnvironmentVariable($_, 'User') })
        if (-not $validKeys -and $provName -ne 'Local') { continue }
        foreach ($mdl in $pc.Models) {
            $idx++
            $others = @($pc.Models | Where-Object { $_ -ne $mdl })
            $keyVar = if ($validKeys.Count -gt 1) { $validKeys[($idx - 1) % $validKeys.Count] } elseif ($validKeys.Count -eq 1) { $validKeys[0] } else { "" }
            $key = if ($keyVar) { [Environment]::GetEnvironmentVariable($keyVar, 'User') } else { "" }
            $combos.Add([PSCustomObject]@{
                Combo     = $idx
                Provider  = $provName
                KeyVar    = $keyVar
                KeyTail   = if ($key -and $key.Length -ge 30) { $key.Substring($key.Length - 6) } else { "??" }
                Model     = $mdl
                BaseUrl   = $pc.BaseUrl
                Fallbacks = $others
                TierMap   = $pc.TierMap
                HasKey    = [bool]$key
            })
        }
    }
    $combos
}

function Probe-Combo([object]$c, [int]$TimeoutSec = 45, [int]$SlowMs = 40000) {
    if (-not $c.HasKey) {
        return [PSCustomObject]@{ Combo = $c.Combo; Provider = $c.Provider; Model = $c.Model; Key = "??"; Http = "-"; Ms = 0; Verdict = "MISSING_KEY"; Detail = ""; Ts = (Get-Date).ToString("o") }
    }
    $probeModel = $c.Model -replace '\[1m\]$',''
    $body = @{ model = $probeModel; max_tokens = 1; messages = @(@{ role = "user"; content = "ping" }) } | ConvertTo-Json -Depth 5 -Compress
    $headers = @{ "Authorization" = "Bearer $([Environment]::GetEnvironmentVariable($c.KeyVar, 'User'))"; "anthropic-version" = "2023-06-01" }
    if ($c.Provider -eq "Local") { $headers["Authorization"] = "Bearer sk-1234" }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        Invoke-WebRequest -Uri ($c.BaseUrl + "/v1/messages") -Method Post -Headers $headers -ContentType "application/json" -Body $body -TimeoutSec $TimeoutSec -UseBasicParsing | Out-Null
        $sw.Stop()
        $ms = $sw.ElapsedMilliseconds
        [PSCustomObject]@{ Combo = $c.Combo; Provider = $c.Provider; Model = $c.Model; Key = $c.KeyTail; Http = "200"; Ms = $ms; Verdict = if ($ms -le $SlowMs) { "WORKING" } else { "SLOW" }; Detail = ""; Ts = (Get-Date).ToString("o") }
    } catch {
        $sw.Stop()
        $sc = $null; $detail = ""
        if ($_.Exception.Response) {
            $sc = [int]$_.Exception.Response.StatusCode
            $rs = $_.Exception.Response.GetResponseStream()
            if ($rs) { $raw = ([IO.StreamReader]::new($rs)).ReadToEnd(); if ($raw -match '"message"\s*:\s*"([^"]{0,160})') { $detail = $Matches[1] } }
        }
        $verdict = switch ($sc) { 401 { "DEAD_KEY" } 403 { "DEAD_KEY" } 402 { "QUOTA_EXHAUSTED" } 404 { "DEAD_MODEL" } 429 { "RATE_LIMITED(alive)" } default { if ($_) { if ($_.Exception.Message -match "timed out|timeout|aborted|canceled") { "TIMEOUT" } else { "ENDPOINT_DOWN" } } else { "ENDPOINT_DOWN" } } }
        $http = if ($sc) { "$sc" } else { "ERR" }
        $tail = $c.KeyTail; $key = [Environment]::GetEnvironmentVariable($c.KeyVar, 'User')
        if ($detail) { $detail = $detail.Replace($key, '<redacted>').Replace($tail, '<redacted>') }
        [PSCustomObject]@{ Combo = $c.Combo; Provider = $c.Provider; Model = $c.Model; Key = $tail; Http = $http; Ms = $sw.ElapsedMilliseconds; Verdict = $verdict; Detail = $detail; Ts = (Get-Date).ToString("o") }
    }
}

function Write-ProbeRow($row) {
    if ($row.Verdict -eq "WORKING") { $color = "Green" }
    elseif ($row.Verdict -in @("SLOW","RATE_LIMITED(alive)","QUOTA_EXHAUSTED")) { $color = "Yellow" }
    else { $color = "Red" }
    Write-Host ("  [{0,2}] {1,-10} {2,-26} key ...{3}  HTTP {4,-5} {5,6}ms  {6}" -f $row.Combo, $row.Provider, $row.Model, $row.Key, $row.Http, $row.Ms, $row.Verdict) -ForegroundColor $color
    if ($row.Detail -and $row.Verdict -notin @("WORKING", "SLOW")) { Write-Host ("         -> " + $row.Detail) -ForegroundColor DarkGray }
}

function Get-SkipCache {
    $log = "$core\.claude-auto-health.jsonl"
    $cache = @{}
    if (-not (Test-Path $log)) { return $cache }
    $cutoff = (Get-Date).AddHours(-4); $cutoffModel = (Get-Date).AddHours(-24); $cutoffTimeout = (Get-Date).AddMinutes(-30)
    Get-Content $log -Tail 2000 -ErrorAction SilentlyContinue | ForEach-Object {
        try { $j = $_ | ConvertFrom-Json; $ts = [datetime]$j.ts; $v = $j.verdict; $c = $j.combo
            if (($v -in @("DEAD_KEY","QUOTA_EXHAUSTED") -and $ts -gt $cutoff) -or ($v -eq "DEAD_MODEL" -and $ts -gt $cutoffModel) -or ($v -eq "TIMEOUT" -and $ts -gt $cutoffTimeout)) { $cache[$c] = $true }
        } catch {}
    }
    $cache
}

function Invoke-ProbeSweep($pool, [int]$stopAfterAlive = 0, [int]$MaxParallel = 4, [int]$TimeoutSec = 45, [int]$SlowMs = 40000) {
    $rows = [System.Collections.Generic.List[psobject]]::new()
    $alive = 0; $completed = 0
    $jobs = @()

    Write-Host "DEBUG: Starting probe sweep for $($pool.Count) combos with $MaxParallel parallel" -ForegroundColor DarkGray

    foreach ($c in $pool) {
        # Limit parallel jobs
        while ((Get-Job -State Running).Count -ge $MaxParallel) {
            Start-Sleep -Milliseconds 100
        }

        Write-Host "DEBUG: Starting job for combo #$($c.Combo) $($c.Provider) $($c.Model)" -ForegroundColor DarkGray
        $job = Start-Job -ScriptBlock {
            param($c, $timeoutSec, $slowMs)
            $key = [Environment]::GetEnvironmentVariable($c.KeyVar, 'User')
            if (-not $key -and $c.Provider -ne "Local") {
                return [PSCustomObject]@{ Combo = $c.Combo; Provider = $c.Provider; Model = $c.Model; Key = "??"; Http = "-"; Ms = 0; Verdict = "MISSING_KEY"; Detail = ""; Ts = (Get-Date).ToString("o") }
            }
            $probeModel = $c.Model -replace '\[1m\]$',''
            $body = @{ model = $probeModel; max_tokens = 1; messages = @(@{ role = "user"; content = "ping" }) } | ConvertTo-Json -Depth 5 -Compress
            $headers = @{ "Authorization" = "Bearer $key"; "anthropic-version" = "2023-06-01" }
            if ($c.Provider -eq "Local") { $headers["Authorization"] = "Bearer sk-1234" }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                Invoke-WebRequest -Uri ($c.BaseUrl + "/v1/messages") -Method Post -Headers $headers -ContentType "application/json" -Body $body -TimeoutSec $timeoutSec -UseBasicParsing | Out-Null
                $sw.Stop()
                $ms = $sw.ElapsedMilliseconds
                [PSCustomObject]@{ Combo = $c.Combo; Provider = $c.Provider; Model = $c.Model; Key = $c.KeyTail; Http = "200"; Ms = $ms; Verdict = if ($ms -le $slowMs) { "WORKING" } else { "SLOW" }; Detail = ""; Ts = (Get-Date).ToString("o") }
            } catch {
                $sw.Stop()
                $sc = $null; $detail = ""
                if ($_.Exception.Response) {
                    $sc = [int]$_.Exception.Response.StatusCode
                    $rs = $_.Exception.Response.GetResponseStream()
                    if ($rs) { $raw = ([IO.StreamReader]::new($rs)).ReadToEnd(); if ($raw -match '"message"\s*:\s*"([^"]{0,160})') { $detail = $Matches[1] } }
                }
                $verdict = switch ($sc) { 401 { "DEAD_KEY" } 403 { "DEAD_KEY" } 402 { "QUOTA_EXHAUSTED" } 404 { "DEAD_MODEL" } 429 { "RATE_LIMITED(alive)" } default { if ($_) { if ($_.Exception.Message -match "timed out|timeout|aborted|canceled") { "TIMEOUT" } else { "ENDPOINT_DOWN" } } else { "ENDPOINT_DOWN" } } }
                $http = if ($sc) { "$sc" } else { "ERR" }
                $tail = $c.KeyTail
                if ($detail) { $detail = $detail.Replace($key, '<redacted>').Replace($tail, '<redacted>') }
                [PSCustomObject]@{ Combo = $c.Combo; Provider = $c.Provider; Model = $c.Model; Key = $tail; Http = $http; Ms = $sw.ElapsedMilliseconds; Verdict = $verdict; Detail = $detail; Ts = (Get-Date).ToString("o") }
            }
        } -ArgumentList $c, $TimeoutSec, $SlowMs
        $jobs += $job
    }

    # Wait for all jobs
    Write-Host "DEBUG: Waiting for $($jobs.Count) jobs..." -ForegroundColor DarkGray
    $results = $jobs | Receive-Job -Wait -AutoRemoveJob
    Write-Host "DEBUG: Got $($results.Count) results" -ForegroundColor DarkGray
    foreach ($r in $results) {
        $rows.Add($r)
        Write-ProbeRow $r
        if ($r.Verdict -in @("WORKING","SLOW","RATE_LIMITED(alive)")) { $alive++ }
        $completed++
        if ($stopAfterAlive -gt 0 -and $alive -ge $stopAfterAlive -and $completed -lt $pool.Count) {
            Write-Host ("  ... early-stop: {0} alive, {1} remain" -f $alive, ($pool.Count - $completed)) -ForegroundColor DarkGray
            # Cancel remaining jobs
            $jobs | Where-Object { $_.State -eq 'Running' } | Stop-Job -Force | Remove-Job -Force
            break
        }
    }
    @($rows)
}

function Write-HealthLog([string]$source, $rows) {
    $log = "$core\.claude-auto-health.jsonl"
    try { if ((Test-Path $log) -and ((Get-Item $log).Length -gt 3MB)) { $keep = @(Get-Content $log -Tail 2000 -ErrorAction Stop); Set-Content -Path $log -Value $keep -ErrorAction Stop } } catch {}
    foreach ($r in $rows) {
        try {
            $d = "$($r.Detail)"; if ($d.Length -gt 120) { $d = $d.Substring(0, 120) }
            if ($d.Length -gt 0) { $lc = [int][char]$d[$d.Length - 1]; if ($lc -ge 0xD800 -and $lc -le 0xDBFF) { $d = $d.Substring(0, $d.Length - 1) } }
            $pv = "$($r.Provider)"; if ($pv.Length -gt 20) { $pv = $pv.Substring(0, 20) }
            $mv = "$($r.Model)"; if ($mv.Length -gt 60) { $mv = $mv.Substring(0, 60) }
            $row = [ordered]@{ v = 1; ts = $r.Ts; src = $source; combo = $r.Combo; provider = $pv; model = $mv; keyTail = $r.Key; http = $r.Http; ms = $r.Ms; verdict = $r.Verdict; detail = $d }
            Add-Content -Path $log -Value ($row | ConvertTo-Json -Compress) -Encoding UTF8 -ErrorAction Stop
        } catch {}
    }
}

function Set-Combo($c) {
    if (-not $c.HasKey -and $c.Provider -ne "Local") { Write-Log "MISSING KEY: $($c.KeyVar)" 'ERR'; return $false }
    $key = if ($c.Provider -eq "Local") { "sk-1234" } else { [Environment]::GetEnvironmentVariable($c.KeyVar, 'User') }
    $env:ANTHROPIC_AUTH_TOKEN = $key
    [Environment]::SetEnvironmentVariable('ANTHROPIC_AUTH_TOKEN', $key, 'User')
    $sp = "$env:USERPROFILE\.claude\settings.json"
    try { $json = Get-Content $sp -Raw | ConvertFrom-Json } catch { $json = @{ env = @{} } | ConvertTo-Json | ConvertFrom-Json }
    $json.env.ANTHROPIC_AUTH_TOKEN = $key
    $json.env.ANTHROPIC_MODEL      = $c.Model
    $json.env.ANTHROPIC_BASE_URL   = $c.BaseUrl
    foreach ($k in $c.TierMap.Keys) { $json.env[$k] = $c.TierMap[$k] }
    $json.fallbackModel = $c.Fallbacks
    $json | ConvertTo-Json -Depth 10 | Set-Content $sp
    Write-Log "[$($c.Provider)] $($c.Model)  |  key $($c.KeyVar) (...$($c.KeyTail))" 'OK'
    $true
}

function Test-HpHasClaude {
    $sshKey = Join-Path $env:USERPROFILE '.ssh\hp_agent'
    $argList = @("-i", $sshKey, "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new", "agent@192.168.X.X", 'export NVM_DIR=$HOME/.nvm && . $NVM_DIR/nvm.sh && command -v claude')
    $pinfo = [System.Diagnostics.ProcessStartInfo]::new()
    $pinfo.FileName = "ssh.exe"; $pinfo.Arguments = ($argList -join ' '); $pinfo.RedirectStandardOutput = $true; $pinfo.RedirectStandardError = $true; $pinfo.UseShellExecute = $false; $pinfo.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($pinfo); $proc.WaitForExit()
    ($proc.StandardOutput.ReadToEnd().Trim() -ne "")
}

function Launch-OnHp($c, [switch]$Resume) {
    $bridgeUrl = "http://192.168.X.X:4000"
    $sshKey = Join-Path $env:USERPROFILE '.ssh\hp_agent'
    $sshOpts = "-i `"$sshKey`" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o ControlMaster=auto -o ControlPath=`"$env:TEMP\ssh_hp_%r@%h:%p`" -o ControlPersist=60"
    $hpHost = "agent@192.168.X.X"
    $key = if ($c.Provider -eq "Local") { "sk-1234" } else { [Environment]::GetEnvironmentVariable($c.KeyVar, 'User') }
    $envBlock = @(
        "export ANTHROPIC_BASE_URL='$bridgeUrl'"
        "export ANTHROPIC_AUTH_TOKEN='$key'"
        "export ANTHROPIC_MODEL='$($c.Model)'"
        ($c.TierMap.GetEnumerator() | ForEach-Object { "export $($_.Key)='$($_.Value)'" })
        "export ANTHROPIC_FALLBACK_MODELS='$($c.Fallbacks | ConvertTo-Json -Compress)'"
    ) -join '; '
    $launchCmd = "export NVM_DIR=`$HOME/.nvm && . `\$NVM_DIR/nvm.sh && $envBlock claude$(if ($Resume) { ' --continue' })"
    Start-Process ssh.exe -ArgumentList @($sshOpts, $hpHost, $launchCmd) -Wait -NoNewWindow
}

function Launch-Local($c, [switch]$Resume) {
    $key = if ($c.Provider -eq "Local") { "sk-1234" } else { [Environment]::GetEnvironmentVariable($c.KeyVar, 'User') }
    $env:ANTHROPIC_AUTH_TOKEN = $key
    $env:ANTHROPIC_MODEL = $c.Model
    $env:ANTHROPIC_BASE_URL = $c.BaseUrl
    foreach ($k in $c.TierMap.Keys) { Set-Item -Path "env:$k" -Value $c.TierMap[$k] }
    $env:ANTHROPIC_FALLBACK_MODELS = $c.Fallbacks | ConvertTo-Json -Compress
    & claude @(if ($Resume) { '--continue' })
}

# ---- ACTION DISPATCH --------------------------------------------------------

switch ($Action) {

    'health' {
        if ($HP) {
            Write-Log "=== HP HEALTH CHECK ===" 'INFO'
            & "$core\claude-hp.ps1" -Health
            break
        }
        Write-Log "=== HEALTH CHECK ===" 'INFO'
        $combos = Build-ComboPool
        $probePool = $combos
        if (-not $NoWait) {
            $bridgeCombos = @($probePool | Where-Object { $_.BaseUrl -match '^http://(localhost|127\.0\.0\.1):' })
            if ($bridgeCombos.Count -and -not (Test-BridgeUp)) {
                Write-Log "Bridge down - skipping $($bridgeCombos.Count) bridge combos" 'WARN'
                $probePool = @($probePool | Where-Object { $_.BaseUrl -notmatch '^http://(localhost|127\.0\.0\.1):' })
            }
        }
        if ($Quick) { $seen = @{}; $probePool = @($probePool | Where-Object { if ($seen.ContainsKey($_.KeyVar)) { $false } else { $seen[$_.KeyVar] = $true; $true } }) }
        Write-Log "Probing $($probePool.Count) combos..." 'INFO'
        Write-Log "DEBUG: probePool combos:" 'DBG'
        $probePool | ForEach-Object { Write-Log "  #$($_.Combo) $($_.Provider) $($_.Model) KeyVar=$($_.KeyVar) HasKey=$($_.HasKey)" 'DBG' }
        $rows = Invoke-ProbeSweep $probePool
        Write-Log "DEBUG: got $($rows.Count) rows from probe sweep" 'DBG'
        Write-HealthLog 'orchestrator' $rows
        $alive = @($rows | Where-Object { $_.Verdict -in @("WORKING","SLOW","RATE_LIMITED(alive)") })
        $working = @($rows | Where-Object { $_.Verdict -eq "WORKING" })
        Write-Log "$($alive.Count)/$($rows.Count) alive ($($working.Count) fast)" 'OK'
        if ($working) { $best = $working | Sort-Object Ms | Select-Object -First 1; Write-Log "Best: #$($best.Combo) $($best.Provider) $($best.Model) $([math]::Round($best.Ms/1000,1))s" 'OK' }
        break
    }

    'auto' {
        Write-Log "=== AUTO MODE ===" 'INFO'
        $combos = Build-ComboPool
        Write-Log "DEBUG: Built $($combos.Count) combos" 'DBG'
        $probePool = $combos
        if (-not $NoWait) {
            $bridgeCombos = @($probePool | Where-Object { $_.BaseUrl -match '^http://(localhost|127\.0\.0\.1):' })
            if ($bridgeCombos.Count -and -not (Test-BridgeUp)) {
                Write-Log "Bridge down - skipping $($bridgeCombos.Count) bridge combos" 'WARN'
                $probePool = @($probePool | Where-Object { $_.BaseUrl -notmatch '^http://(localhost|127\.0\.0\.1):' })
            }
        }
        if (-not $Fresh) {
            $skip = Get-SkipCache
            if ($skip.Count) { $probePool = @($probePool | Where-Object { -not $skip.ContainsKey($_.Combo) }); Write-Log "Skip cache: $($skip.Count) combos skipped" 'DBG' }
        }
        if ($Quick) { $seen = @{}; $probePool = @($probePool | Where-Object { if ($seen.ContainsKey($_.KeyVar)) { $false } else { $seen[$_.KeyVar] = $true; $true } }) }
        Write-Log "Final pool: $($probePool.Count) combos" 'INFO'
        Write-Log "DEBUG: probePool combos:" 'DBG'
        $probePool | ForEach-Object { Write-Log "  #$($_.Combo) $($_.Provider) $($_.Model) KeyVar=$($_.KeyVar) HasKey=$($_.HasKey)" 'DBG' }
        Write-Log "DEBUG: About to call Invoke-ProbeSweep" 'DBG'
        $rows = Invoke-ProbeSweep $probePool -stopAfterAlive (if ($Full) { 0 } else { 4 })
        Write-Log "DEBUG: Returned from Invoke-ProbeSweep with $($rows.Count) rows" 'DBG'
        Write-HealthLog 'orchestrator' $rows
        $working = @($rows | Where-Object { $_.Verdict -eq "WORKING" } | Sort-Object Ms)
        $slow    = @($rows | Where-Object { $_.Verdict -eq "SLOW" } | Sort-Object Ms)
        $rated   = @($rows | Where-Object { $_.Verdict -eq "RATE_LIMITED(alive)" } | Sort-Object Ms)
        $pick = if ($working) { $working[0] } elseif ($slow) { $slow[0] } elseif ($rated) { $rated[0] } else { $null }
        if (-not $pick) { Write-Log "No alive endpoints" 'ERR'; exit 1 }
        Write-Log "PICK: #$($pick.Combo) $($pick.Provider) $($pick.Model) - $($pick.Verdict) ($([math]::Round($pick.Ms/1000,1))s)" (if ($pick.Verdict -eq "WORKING") { 'OK' } else { 'WARN' })
        $target = $combos | Where-Object { $_.Combo -eq $pick.Combo } | Select-Object -First 1
        if ($DryRun) { Write-Log "DRY RUN: #$($target.Combo) $($target.Provider) $($target.Model) fallbacks: $($target.Fallbacks -join ', ')" 'WARN'; break }
        if (-not $NoWait -and $target.BaseUrl -match '^http://(localhost|127\.0\.0\.1):') { Ensure-Bridge | Out-Null }
        if (-not (Set-Combo $target)) { exit 1 }
        if ($HP) { Launch-OnHp $target -Resume:$Resume } else { Launch-Local $target -Resume:$Resume }
        break
    }

    'launch' {
        Write-Log "=== MANUAL LAUNCH ===" 'INFO'
        $combos = Build-ComboPool
        $target = if ($Model -and $Provider) { $combos | Where-Object { $_.Model -eq $Model -and $_.Provider -eq $Provider } | Select-Object -First 1 }
                  elseif ($Model) { $combos | Where-Object { $_.Model -eq $Model } | Select-Object -First 1 }
                  else { $combos | Where-Object { $_.Provider -eq "Groq" } | Select-Object -First 1 }
        if (-not $target) { Write-Log "Combo not found" 'ERR'; exit 1 }
        if (-not $NoWait -and $target.BaseUrl -match '^http://(localhost|127\.0\.0\.1):') { Ensure-Bridge | Out-Null }
        if (-not (Set-Combo $target)) { exit 1 }
        if ($HP) { Launch-OnHp $target -Resume:$Resume } else { Launch-Local $target -Resume:$Resume }
        break
    }

    'doctor' {
        & "$root\cc-doctor.ps1" @(if ($Probe) { '-Probe' })
        break
    }

    'trend' {
        & "$root\cc-trend.ps1" -Days $Days -Combo $Combo
        break
    }

    'watch' {
        $args = @()
        if ($Register) { $args += '-Register' }
        elseif ($Unregister) { $args += '-Unregister' }
        elseif ($Status) { $args += '-Status' }
        elseif ($RunNow) { $args += '-RunNow' }
        elseif ($TestToast) { $args += '-TestToast' }
        else { $args += '-RunNow' }  # default: run once now
        & "$core\cc-nightly.ps1" @args
        break
    }

    'snapshot' {
        $args = @()
        if ($List) { $args += '-List' }
        elseif ($Register) { $args += '-Register' }
        elseif ($Unregister) { $args += '-Unregister' }
        else { }  # default: create snapshot
        & "$core\cc-snapshot.ps1" @args
        break
    }

    'bridge' {
        $args = @("-Port $Port")
        if ($Verify) { $args = '-Verify' + $args }
        elseif ($Stop) { $args = '-Stop' + $args }
        & "$core\cc-bridge.ps1" @args
        break
    }

    'register-all' {
        Write-Log "Registering all scheduled tasks..." 'INFO'
        & "$core\cc-nightly.ps1" -Register
        & "$core\cc-snapshot.ps1" -Register
        Write-Log "All tasks registered" 'OK'
        break
    }

    'unregister-all' {
        Write-Log "Unregistering all scheduled tasks..." 'INFO'
        & "$core\cc-nightly.ps1" -Unregister
        & "$core\cc-snapshot.ps1" -Unregister
        Write-Log "All tasks unregistered" 'OK'
        break
    }

    default {
        Write-Log "Unknown action: $Action" 'ERR'
        exit 1
    }
}

# Session registry for peer discovery
$script:sessionRegistryDir = Join-Path $root '.claude\sessions'
$script:sessionId = "cc-orchestrator-$PID-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
$script:sessionFile = Join-Path $script:sessionRegistryDir "$script:sessionId.json"

function Register-Session {
    if (-not (Test-Path $script:sessionRegistryDir)) { New-Item -ItemType Directory -Path $script:sessionRegistryDir -Force | Out-Null }
    @{ id = $script:sessionId; pid = $PID; start = (Get-Date).ToString("o"); cwd = $PSScriptRoot; launcher = "cc-orchestrator.ps1"; args = $Action } | ConvertTo-Json -Depth 3 | Set-Content -Path $script:sessionFile -Encoding utf8
}
function Unregister-Session { try { Remove-Item -Path $script:sessionFile -Force -ErrorAction SilentlyContinue } catch {} }

Register-Session
$global:sessionRegistered = $true
trap { if ($global:sessionRegistered) { Unregister-Session }; exit 1 }

# (Action dispatch above runs, then falls through here)
Unregister-Session