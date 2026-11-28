# cc-nightly.ps1
# Autonomous overnight watchdog for the free-routing stack.
#
# WHY: provider deaths happen at night (OpenRouter killed gpt-oss-20b:free
# mid-day 2026-08-23; the stealth/ox-alpha promo was scheduled to end
# 2026-08-24). Until now nobody knew until the next human ran a probe. This
# task probes the FULL pool nightly, diffs the result against the previous
# night, and leaves two artifacts:
#   * .claude-auto-status.json   - machine-readable latest results + detected
#                                  changes; consumed by cc-doctor.ps1's
#                                  OVERNIGHT section
#   * nightly-digest.log         - human-readable append-only history
#
# HOW IT PROBES: it does NOT reimplement probing - it invokes the launcher's
# public `-Health` surface (which already writes telemetry rows to
# .claude-auto-health.jsonl with zero code duplication) and then reads back
# only the rows this run produced. If claude-auto.ps1's probe logic evolves,
# nightly inherits the evolution automatically. -Health mutates nothing.
#
# SCHEDULING: `-Register` creates a daily 03:17 Scheduled Task (off-minute on
# purpose). The laptop is usually ASLEEP then - that is fine: WakeToRun tries
# to wake, and StartWhenAvailable catches the task up at the NEXT wake (lid
# open / morning boot), so you get fresh deltas whenever you start using the
# machine. Runs on battery. `-Unregister` removes it. `-Status` shows state.
#
# COST: one max_tokens=1 ping per combo (16 requests/night) - negligible, but
# they DO count against free daily quotas; that cost is the point of watching.
#
# Exit codes: 0 = report written, 1 = environment problem (missing launcher),
# 2 = probe produced no usable rows (network down etc. - logged, non-fatal).

param(
    [switch]$Register,
    [switch]$Unregister,
    [switch]$Status,
    [switch]$RunNow,
    [switch]$TestToast,
    [switch]$CheckClaudeRunning,  # internal: scheduled task passes this to bypass the terminal check
    [int]$TimeoutSec = 25
)

$taskName   = 'CC-Nightly-Health'
$launcher   = Join-Path $PSScriptRoot 'claude-auto.ps1'
$snapPath   = Join-Path $PSScriptRoot '.claude-auto-status.json'
$digestPath = Join-Path $PSScriptRoot 'nightly-digest.log'

$script:aliveVerdicts = @('WORKING', 'SLOW', 'RATE_LIMITED(alive)')
function Test-AliveClass([string]$v) { return ($v -in $script:aliveVerdicts) }

function Check-ClaudeTerminalRunning {
    # Check if there's a Claude Code terminal session running in this folder
    try {
        # Get all PowerShell processes
        $powershellProcesses = Get-Process -Name powershell -ErrorAction SilentlyContinue
        $myPID = $PID

        foreach ($proc in $powershellProcesses) {
            try {
                # Skip self
                if ($proc.Id -eq $myPID) { continue }
                # Get the command line for each PowerShell process
                $cmdLine = (Get-CimInstance Win32_Process -Filter "ProcessId = $($proc.Id)" -ErrorAction SilentlyContinue).CommandLine
                # Match actual claude CLI or launcher, not just "claude" in args like -CheckClaudeRunning
                if ($cmdLine -match "(claude(-code)?(\.exe)?|claude-auto\.ps1|cc-local\.ps1)" -and $cmdLine -like "*P:\ClaudeCode-Setup*") {
                    return $true
                }
            } catch {
                # Continue if we can't get command line for a process
                continue
            }
        }

        # Also check for claude.exe processes directly
        $claudeProcesses = Get-Process -Name claude -ErrorAction SilentlyContinue
        foreach ($proc in $claudeProcesses) {
            try {
                $cmdLine = (Get-CimInstance Win32_Process -Filter "ProcessId = $($proc.Id)" -ErrorAction SilentlyContinue).CommandLine
                if ($cmdLine -like "*P:\ClaudeCode-Setup*") {
                    return $true
                }
            } catch {
                continue
            }
        }

        return $false
    } catch {
        # If anything goes wrong, assume Claude is not running to be safe
        return $false
    }
}

# BRIDGE AWARENESS (2026-08-26): claude-auto.ps1's NVIDIA/Groq combos route
# through the local LiteLLM translation proxy on 127.0.0.1:4000, and probe
# paths NEVER boot processes (launcher BRIDGE CONTRACT) - so on any night the
# proxy is down those combos produce no rows at all. Without special handling
# each such night emitted four spurious "MISSING" change-lines: digest
# cry-wolf that would bury real DIED deltas. Mirrors claude-auto.ps1's
# Test-BridgeUp - KEEP IN SYNC there (127.0.0.1, never localhost: ~2s .NET
# ::1 stall before IPv4 fallback loses the 2s cap).
function Test-BridgeUp {
    try {
        $r = Invoke-WebRequest -Uri 'http://127.0.0.1:4000/health/liveliness' -UseBasicParsing -TimeoutSec 2
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}
# Providers whose combos are bridge-backed (KEEP IN SYNC with claude-auto.ps1's
# pool construction / cc-doctor.ps1's tables).
$bridgeProviders = @('NVIDIA', 'Groq', 'Uno', 'Local')

function Add-Digest([string]$line) {
    # Append-only history, size-bounded the same way as the health log.
    try {
        Add-Content -Path $digestPath -Value $line -Encoding UTF8 -ErrorAction Stop
        if ((Test-Path $digestPath) -and ((Get-Item $digestPath).Length -gt 256KB)) {
            $keep = @(Get-Content $digestPath -Tail 400 -ErrorAction Stop)
            Set-Content -Path $digestPath -Value $keep -Encoding UTF8 -ErrorAction Stop
        }
    } catch {}
}

# ===== RED-ALERT TOAST (deaths only) =========================================
# Executor's 2026-08-25 review point: "add push delivery or admit you're
# decorating logs." Middle path: a stock Windows toast (WinRT, zero deps, no
# module installs) on NEW POOL DEATHS ONLY - never RECOVER/COVERED/UNCOVERED/
# SHIFTED/BASELINE - so the alarm channel stays cry-wolf-free by construction.
# BEST EFFORT by design: toasts render when the watch fires while you are
# logged in (the typical morning catch-up case); a pure S4U run launched from
# a locked/asleep session may have them dropped silently by Windows - the
# digest remains the durable record either way. Every failure below is
# swallowed ON PURPOSE: alerting must never be able to break watching.
# Probe the renderer interactively anytime: .\cc-nightly.ps1 -TestToast
function Invoke-RedToast([string]$headline) {
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
        $t = $xml.GetElementsByTagName('text')
        [void]$t.Item(0).AppendChild($xml.CreateTextNode('CC routing: pool death'))
        [void]$t.Item(1).AppendChild($xml.CreateTextNode($headline))
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('Microsoft.Windows.PowerShell').Show([Windows.UI.Notifications.ToastNotification]::new($xml))
    } catch {}
}

if ($TestToast) {
    # Exercises the exact code path a real DIED night takes; touches nothing.
    Invoke-RedToast 'TEST - e.g. 14/16 alive - DIED # 5 openrouter/free (WORKING -> DEAD_MODEL)'
    Write-Host "[ .. ] test toast dispatched (renders only if this session may show toasts)." -ForegroundColor Cyan
    exit 0
}

# ===== TASK MANAGEMENT MODES =================================================
if ($Register -or $Unregister -or $Status) {
    if ($Register) {
        if (-not (Test-Path $launcher)) {
            Write-Host "[FAIL] launcher not found: $launcher" -ForegroundColor Red; exit 1
        }
        $action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
                   -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -CheckClaudeRunning"
        $trigger = New-ScheduledTaskTrigger -Daily -At '03:17'
        # NOTE plural: -AllowStartIfOnBattery does not exist; -AllowStartIfOnBatteries does.
        $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
                    -DontStopIfGoingOnBatteries -WakeToRun -ExecutionTimeLimit (New-TimeSpan -Hours 1)
        # S4U: runs without a stored password even when the session is logged off
        # (survives overnight reboot-to-lock-screen); -Force makes re-register atomic.
        $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType S4U -RunLevel Limited
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings `
            -Description 'Free-routing overnight health watch (probe pool, diff vs yesterday)' -Force | Out-Null
        Write-Host "[ OK ] Scheduled task '$taskName' registered: daily 03:17 (+catch-up on next wake)" -ForegroundColor Green
        Write-Host "       Remove anytime: .\cc-nightly.ps1 -Unregister" -ForegroundColor DarkGray
        exit 0
    }
    if ($Unregister) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Host "[ OK ] Scheduled task '$taskName' removed (if it existed)." -ForegroundColor Green
        exit 0
    }
    if ($Status) {
        $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($t) {
            $info = $t | Get-ScheduledTaskInfo
            Write-Host ("[ OK ] '{0}' state={1} lastRun={2} lastResult={3} nextRun={4}" -f `
                $taskName, $t.State, $info.LastRunTime, $info.LastTaskResult, $info.NextRunTime) -ForegroundColor Green
        } else {
            Write-Host "[WARN] '$taskName' not registered - nightly watching is OFF." -ForegroundColor Yellow
        }
        if (Test-Path $snapPath) {
            $ageMin = [int]((Get-Date) - (Get-Item $snapPath).LastWriteTime).TotalMinutes
            Write-Host ("       snapshot age: {0} min ({1})" -f $ageMin, $snapPath) -ForegroundColor DarkGray
        } else {
            Write-Host "       no snapshot yet (first -RunNow will create the baseline)" -ForegroundColor DarkGray
        }
        exit 0
    }
}

# ===== WATCH RUN (default, or -RunNow) ======================================
if (-not (Test-Path $launcher)) {
    Write-Host "[FAIL] launcher not found: $launcher" -ForegroundColor Red; exit 1
}

# Check if Claude Code terminal is running - only proceed if it is
# Scheduled task passes -CheckClaudeRunning to bypass this (its own cmdline matches "claude")
if (-not $CheckClaudeRunning -and -not (Check-ClaudeTerminalRunning)) {
    Write-Host "[SKIP] Claude Code terminal not running - skipping nightly health check" -ForegroundColor DarkGray
    exit 0
}

# Backdate generously: WakeToRun boxes can see NTP step the clock backward
# mid-sweep, which would otherwise stamp every row before $startTs and drop
# the whole run into a spurious WATCH FAILED. Extra window is harmless -
# src=health + per-combo dedupe absorb any overlap from concurrent writers.
$startTs = (Get-Date).AddSeconds(-120)
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -Health -TimeoutSec $TimeoutSec *> $null

# Read back ONLY rows this run produced (src=health guard excludes doctor/auto).
$rows = @()
try { $lines = @(Get-Content (Join-Path $PSScriptRoot '.claude-auto-health.jsonl') -Tail 120 -ErrorAction Stop) } catch { $lines = @() }
foreach ($ln in $lines) {
    try {
        $o = $ln | ConvertFrom-Json
        if ("$($o.src)" -ne 'health') { continue }
        $idx = 0
        if (-not [int]::TryParse("$($o.combo)", [ref]$idx)) { continue }
        $dt = [datetime]::MinValue
        if (-not [datetime]::TryParseExact("$($o.ts)", 'o', $null, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$dt)) { continue }
        if ($dt -lt $startTs) { continue }
        $msV = 0
        if (-not [int]::TryParse("$($o.ms)", [ref]$msV)) { $msV = 0 }
        $rows += [pscustomobject]@{
            Combo = $idx; Provider = "$($o.provider)"; Model = "$($o.model)"
            KeyTail = "$($o.keyTail)"; Http = "$($o.http)"; Ms = $msV; Verdict = "$($o.verdict)"; TsDt = $dt
        }
    } catch { continue }
}

if (-not $rows.Count) {
    Add-Digest ("{0} | WATCH FAILED: no probe rows captured (network down? launcher broken?)" -f (Get-Date -Format 'yyyy-MM-dd HH:mm'))
    Write-Host "[FAIL] no probe rows captured - see health log / run -Health manually." -ForegroundColor Red
    exit 2
}
# Dedupe to newest row per combo. Explicit max-TsDt compare - PS 5.1's
# Sort-Object is NOT stable, so "sort then overwrite" could keep the OLDER
# duplicate when a combo appears twice (overlapping writers).
$newest = @{}
foreach ($r in $rows) {
    if (-not $newest.ContainsKey($r.Combo) -or $r.TsDt -gt $newest[$r.Combo].TsDt) { $newest[$r.Combo] = $r }
}

# Load previous snapshot (any failure = treat as first run).
$prev = $null
try {
    if (Test-Path $snapPath) { $prev = Get-Content $snapPath -Raw | ConvertFrom-Json }
} catch { $prev = $null }

# Diff against previous snapshot.
$changes = @()
$bridgeDown = @()
if ($prev -and $prev.results) {
    $prevByCombo = @{}
    foreach ($p in $prev.results) { $prevByCombo[[int]$p.combo] = $p }

    # --- BRIDGE-DOWN CARRYOVER: a bridge-class combo absent from tonight's rows
    # while the local proxy is offline is UNPROBED, not dead. Carry last-known
    # identity forward as verdict BRIDGE_DOWN so totals stay honest (alive
    # excludes it, total counts it) and it participates in the transition diff
    # below (alive->BRIDGE_DOWN = UNCOVERED, BRIDGE_DOWN->probed-alive =
    # COVERED). Recorded as an observation, NOT a change: steady-state
    # proxy-down nights must stay silent in the digest. Synthetic rows exist
    # ONLY in this snapshot; .claude-auto-health.jsonl is untouched, so the
    # launcher's -Auto skip cache can never see a BRIDGE_DOWN verdict.
    # Edge accepted: proxy UP but a bridge combo still absent -> falls through
    # to genuine MISSING below (the pool itself changed mid-flight).
    $proxyUp = Test-BridgeUp
    foreach ($k in (@($prevByCombo.Keys) | Sort-Object)) {
        if ($newest.ContainsKey([int]$k)) { continue }
        $p = $prevByCombo[$k]
        if ((-not $proxyUp) -and ($bridgeProviders -contains "$($p.provider)")) {
            $newest[[int]$k] = [pscustomobject]@{
                Combo = [int]$k; Provider = "$($p.provider)"; Model = "$($p.model)"
                KeyTail = "$($p.keyTail)"; Http = "-"; Ms = 0; Verdict = "BRIDGE_DOWN"
                TsDt = (Get-Date)
            }
            $bridgeDown += [int]$k
        } else {
            $changes += ("MISSING #{0,2} probed last night but not this time" -f $k)
        }
    }

    foreach ($idx in ($newest.Keys | Sort-Object)) {
        $now = $newest[$idx]
        if (-not $prevByCombo.ContainsKey($idx)) {
            $changes += ("NEW     #{0,2} {1} -> {2}" -f $idx, $now.Model, $now.Verdict)
            continue
        }
        $was = $prevByCombo[$idx]
        $wasAlive = Test-AliveClass "$($was.verdict)"; $nowAlive = Test-AliveClass $now.Verdict
        # Bridge verbs FIRST: an alive->BRIDGE_DOWN flip is coverage lost, not a
        # death (the model was never probed), and would otherwise read as DIED.
        if ("$($now.Verdict)" -eq "BRIDGE_DOWN") {
            if ($wasAlive) {
                $changes += ("UNCOVERED #{0,2} {1}  (proxy down - not probed tonight)" -f $idx, $now.Model)
            }
            # prev also BRIDGE_DOWN -> steady state: no line, no noise.
        } elseif ("$($was.verdict)" -like 'BRIDGE_DOWN*') {
            $changes += ("COVERED #{0,2} {1}  ({2} -> {3})" -f $idx, $now.Model, $was.verdict, $now.Verdict)
        } elseif ($wasAlive -and -not $nowAlive) {
            $changes += ("DIED    #{0,2} {1}  ({2} -> {3})" -f $idx, $now.Model, $was.verdict, $now.Verdict)
        } elseif (-not $wasAlive -and $nowAlive) {
            $changes += ("RECOVER #{0,2} {1}  ({2} -> {3})" -f $idx, $now.Model, $was.verdict, $now.Verdict)
        } elseif (-not $wasAlive -and -not $nowAlive -and ("$($was.verdict)" -ne $now.Verdict)) {
            $changes += ("SHIFTED #{0,2} {1}  ({2} -> {3})" -f $idx, $now.Model, $was.verdict, $now.Verdict)
        }
    }
} else {
    $changes += 'BASELINE established (first watch run - deltas start next run)'
}

# Persist snapshot for cc-doctor's OVERNIGHT section.
$snapOut = [ordered]@{
    v       = 1
    ts      = (Get-Date).ToString('o')
    alive   = @($newest.Values | Where-Object { Test-AliveClass $_.Verdict }).Count
    total   = @($newest.Values).Count
    changes = @($changes)
    results = @(@($newest.Values | Sort-Object Combo | ForEach-Object {
        [ordered]@{ combo = $_.Combo; provider = $_.Provider; model = $_.Model; keyTail = $_.KeyTail; http = $_.Http; ms = $_.Ms; verdict = $_.Verdict }
    }))
}
try { $snapOut | ConvertTo-Json -Depth 5 | Set-Content -Path $snapPath -Encoding UTF8 -ErrorAction Stop } catch {}

# Digest line(s).
Add-Digest ("{0} | WATCH: {1}/{2} alive | {3} change(s)" -f (Get-Date -Format 'yyyy-MM-dd HH:mm'), $snapOut.alive, $snapOut.total, @($changes).Count)
foreach ($c in $changes) { Add-Digest ("           $c") }
# Bridge-down nights: one INFO line, not per-combo change spam (see carryover above).
if ($bridgeDown.Count) {
    Add-Digest ("           bridge down: {0} unprobed tonight (local proxy offline; launch paths auto-boot it, or .\cc-bridge.ps1 to start manually)" -f (($bridgeDown | Sort-Object | ForEach-Object { "#{0}" -f $_ }) -join ' '))
}

# Red-alert toast: new pool DEATHS only (why never anything else is documented
# at Invoke-RedToast above). Headline = alive ratio + first DIED line, capped.
$diedLines = @($changes | Where-Object { $_ -like 'DIED*' })
if ($diedLines.Count) {
    $head = ("{0}/{1} alive - {2}" -f $snapOut.alive, $snapOut.total, ("$($diedLines[0])" -replace '\s+', ' '))
    if ($head.Length -gt 120) { $head = $head.Substring(0, 117) + '...' }
    if ($diedLines.Count -gt 1) { $head = "$head (+$($diedLines.Count - 1) more)" }
    Invoke-RedToast $head
}

$color = 'Green'; if ($diedLines.Count) { $color = 'Red' }
elseif (@($changes).Count) { $color = 'Yellow' }
Write-Host ("[NIGHTLY] {0}/{1} alive, {2} change(s){3}" -f $snapOut.alive, $snapOut.total, @($changes).Count, $(if (Test-Path $digestPath) { " -> nightly-digest.log" } else { "" })) -ForegroundColor $color
exit 0
