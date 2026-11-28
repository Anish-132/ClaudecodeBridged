# cc-bridge.ps1
# Anthropic-to-OpenAI translation bridge for the combos Claude Code can't reach
# directly (NVIDIA NIM + Groq serve only OpenAI-shaped /v1/chat/completions;
# CC speaks Anthropic-shaped /v1/messages).
#
# WHY THIS EXISTS (settled overnight 2026-08-25, see MORNING-REPORT.md):
# CLAUDE.md gotcha #5 spent days asking "route shape or model death?" about
# the four instant-404 NIM/Groq combos. Answer, proven live with max_tokens=1:
#   - Groq gpt-oss-120b/20b ....... ALIVE on native endpoint (200, ~0.4-0.6s)
#                                   -> pure route shape. The bridge revives them.
#   - nvidia/nemotron-3-ultra ..... slug was TRUNCATED in the launcher; real
#                                   slug nemotron-3-ultra-550b-a55b works (200).
#   - zai-org/glm-5.2 ............. genuinely removed from NIM's catalog.
# The bridge is the already-present litellm-env venv + litellm-config.yaml
# (whose cloud entries were slug-corrected the same night). It adds one local
# hop (~1-3ms) that is noise next to cloud RTT.
#
# ALWAYS 127.0.0.1, NEVER localhost: .NET stalls ~2s resolving localhost on
# this machine (dead ::1 attempt before IPv4 fallback; measured 2057ms vs
# 92ms). claude-auto.ps1's bridge combos therefore point at 127.0.0.1 too.
#
# USAGE
#   .\cc-bridge.ps1             -> boot proxy on :4000, wait healthy, print how
#                                  to point CC at it (ANTHROPIC_BASE_URL +
#                                  one of the model_name values below)
#   .\cc-bridge.ps1 -Verify     -> 4-model end-to-end test through a RUNNING
#                                  bridge (CC's exact wire format); exit 1 on fail
#   .\cc-bridge.ps1 -Stop       -> kill litellm processes launched from this venv
#   .\cc-bridge.ps1 -Port 4010  -> alternate port (4010 was used for testing)
#
# MODEL NAMES served (from litellm-config.yaml, corrected 2026-08-25):
#   groq-120b groq-20b nvidia-super nvidia-nemotron local-chat
#   (+ cloud-or-N-free / stealth-N OpenRouter entries)
#
# WINDOWS GOTCHA baked in: LiteLLM's startup banner uses Unicode box-drawing
# characters; under redirected stdout PowerShell defaults to cp1252 and the
# banner echo KILLS startup (UnicodeEncodeError before bind). PYTHONIOENCODING
# / PYTHONUTF8=1 are set here so boots survive redirection and scheduled runs.
#
# KEYS: never appear here. LiteLLM resolves os.environ/CC_* from User-scope
# env vars at config load (same indirection rule as everything in this folder).

param(
    [switch]$Verify,
    [switch]$Stop,
    [int]$Port = 4000
)

$root      = $PSScriptRoot
$litellmExe = Join-Path $root 'litellm-env\Scripts\litellm.exe'
$configPath = Join-Path $root 'litellm-config.yaml'

function Get-LitellmPids {
    $pids = @()
    Get-Process | Where-Object { $_.ProcessName -like "*python*" -or $_.ProcessName -like "*litellm*" } | ForEach-Object {
        try {
            $cmdLine = (Get-CimInstance Win32_Process -Filter "ProcessId = $($_.Id)" -ErrorAction SilentlyContinue).CommandLine
            if ($cmdLine -and $cmdLine -like "*litellm*") { $pids += $_.Id }
        } catch {}
    }
    return ,$pids
}

if ($Stop) {
    $targets = Get-LitellmPids
    if (-not $targets.Count) { Write-Host "[ OK ] no litellm processes running." -ForegroundColor DarkGray; exit 0 }
    foreach ($t in $targets) { Stop-Process -Id $t -Force -ErrorAction SilentlyContinue }
    Write-Host ("[ OK ] stopped {0} litellm process(es): {1}" -f $targets.Count, ($targets -join ', ')) -ForegroundColor Green
    exit 0
}

if ($Verify) {
    # End-to-end proof in CC's exact wire format. max_tokens=8 not 1: nemotron
    # reasoning models spend tokens on reasoning first; 1 returns empty content
    # and would read as a false failure.
    $models = @("groq-120b", "groq-20b", "nvidia-super", "nvidia-nemotron")
    $fails = 0
    foreach ($m in $models) {
        $body = @{ model = $m; max_tokens = 8; messages = @(@{ role = "user"; content = "Reply with the single word OK" }) } | ConvertTo-Json -Depth 5
        $headers = @{
            "Authorization"     = "Bearer sk-1234"   # no master_key set -> ignored by the proxy
            "anthropic-version" = "2023-06-01"
            "Content-Type"      = "application/json"
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $resp = Invoke-WebRequest -Uri ("http://127.0.0.1:{0}/v1/messages" -f $Port) -Method Post -Headers $headers -Body $body -TimeoutSec 60 -UseBasicParsing
            $sw.Stop()
            Write-Host ("[ OK ] {0,-18} HTTP {1}  {2,6}ms" -f $m, $resp.StatusCode, $sw.ElapsedMilliseconds) -ForegroundColor Green
        } catch {
            $sw.Stop()
            $sc = "?"
            try { if ($_.Exception.Response) { $sc = [int]$_.Exception.Response.StatusCode } } catch {}
            Write-Host ("[FAIL] {0,-18} HTTP {1}  {2,6}ms  {3}" -f $m, $sc, $sw.ElapsedMilliseconds, $_.Exception.Message) -ForegroundColor Red
            $fails++
        }
        Start-Sleep -Seconds 1
    }
    if ($fails) { Write-Host "`n$fails/$($models.Count) bridge routes FAILED" -ForegroundColor Red; exit 1 }
    Write-Host "`nAll $($models.Count) bridge routes speak Anthropic-shape fluently." -ForegroundColor Green
    exit 0
}

# ===== DEFAULT: BOOT ========================================================
if (-not (Test-Path $litellmExe)) { Write-Host "[FAIL] venv missing: $litellmExe" -ForegroundColor Red; exit 1 }

$existing = Get-LitellmPids
if ($existing.Count) {
    Write-Host ("[ .. ] killing {0} stale litellm process(es) first (same hard-reset pattern as the launchers)" -f $existing.Count) -ForegroundColor DarkGray
    foreach ($t in $existing) { Stop-Process -Id $t -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
}

# UTF-8 stdio: without it the Unicode banner crashes startup on redirected output.
$env:PYTHONIOENCODING = 'utf-8'
$env:PYTHONUTF8       = '1'

Write-Host "[ .. ] booting LiteLLM on port $Port ..." -ForegroundColor Cyan
# Boot logs live in logs\ (neutral name, overwritten each boot - diagnostics,
# not history). They used to land in overnight-2026-08-25\, a past-night folder
# every future boot would keep stomping on; that folder is retired (contents
# merged into docs\overnight-2026-08-25\ per its HOLD-NOTE.txt).
$logDir = Join-Path $root 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$proc = Start-Process -FilePath $litellmExe `
    -ArgumentList @('--config', ('"{0}"' -f $configPath), '--host', $(if ($env:CC_BRIDGE_HOST) { $env:CC_BRIDGE_HOST } else { '127.0.0.1' }), '--port', "$Port") `
    -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput (Join-Path $logDir 'litellm-boot.log') `
    -RedirectStandardError  (Join-Path $logDir 'litellm-boot.err.log')

$healthy = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 2
    try {
        # 127.0.0.1 not localhost: .NET stalls ~2s on a dead ::1 attempt before
        # IPv4 fallback (measured 2057ms vs 92ms) - would flake every poll.
        $r = Invoke-WebRequest -Uri ("http://127.0.0.1:{0}/health/liveliness" -f $Port) -UseBasicParsing -TimeoutSec 3
        if ($r.StatusCode -eq 200) { $healthy = $true; break }
    } catch {}
}
if (-not $healthy) {
    Write-Host "[FAIL] proxy did not go healthy in 60s (pid $($proc.Id)); logs: logs\litellm-boot.*.log" -ForegroundColor Red
    exit 1
}

Write-Host ("[ OK ] bridge UP on http://127.0.0.1:{0}  (pid {1})" -f $Port, $proc.Id) -ForegroundColor Green
Write-Host ""
Write-Host "Point Claude Code at it by setting (settings.json env block or shell env):" -ForegroundColor Cyan
Write-Host ("  ANTHROPIC_BASE_URL  = http://127.0.0.1:{0}" -f $Port) -ForegroundColor Gray
Write-Host   "  ANTHROPIC_AUTH_TOKEN= sk-1234                      (any value; no master_key)" -ForegroundColor Gray
Write-Host   "  ANTHROPIC_MODEL     = groq-120b | groq-20b | nvidia-super | nvidia-nemotron | local-chat" -ForegroundColor Gray
Write-Host ""
Write-Host "Then verify end-to-end:  .\cc-bridge.ps1 -Verify" -ForegroundColor Cyan
Write-Host "When done:               .\cc-bridge.ps1 -Stop" -ForegroundColor DarkGray
exit 0
