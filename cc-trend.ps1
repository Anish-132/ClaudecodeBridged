# cc-trend.ps1
# Reliability analytics over the probe telemetry that claude-auto.ps1 (-Health,
# -Auto) and cc-doctor.ps1 (-Probe) append to .claude-auto-health.jsonl.
#
# WHY: before this, every session re-learned provider health from zero - which
# tiers die, how fast they come back, and whether a combo is decaying were all
# tribal memory re-derived per incident. This turns the JSONL into: per-combo
# uptime%, median alive latency, last-seen-alive age, and alive<->dead
# transition incidents (the exact signal the NVIDIA/Groq route-shape-vs-
# model-death question needs - empty-body 404s recurring for days = route
# shape; intermittent = quota).
#
# READ-ONLY by contract: never writes anything, fully offline. The log itself
# holds tails/lengths/booleans only (see claude-auto.ps1 TELEMETRY CONTRACT).
# Corrupt/truncated lines are counted and skipped, never fatal. Exit codes:
# 0 = report produced (even with warnings), 1 = log missing/unreadable.
#
# Flags:
#   -Days N    stats window in days (default 7); last-seen always uses full history
#   -Combo N   restrict to one combo index (1-based)
#   -Path X    alternate log path (offline testing / other machines)

param(
    [int]$Days = 7,
    [int]$Combo = 0,
    [string]$Path = "$PSScriptRoot\core\.claude-auto-health.jsonl",
    [switch]$Stream  # streaming mode: line-by-line load, keeps only window + last-seen per combo (+ full history for -Combo or window combos)
)

$script:corrupt = 0

function Format-Age([datetime]$t) {
    $m = [int]((Get-Date) - $t).TotalMinutes
    if ($m -lt 1)     { return "now" }
    if ($m -lt 60)    { return "${m}m" }
    if ($m -lt 1440)  { return "{0}h" -f [int]($m / 60) }
    return "{0}d" -f [int]($m / 1440)
}

function Get-MedianMs($values) {
    # $values: raw ms values (defensively coerced - a schema-valid row with a
    # hand-edited non-numeric ms must not kill the whole report).
    if (-not $values) { return "-" }
    $nums = @($values | Where-Object { "$($_)" -match '^\d+$' } | ForEach-Object { [int]$_ })
    if (-not $nums.Count) { return "-" }
    $s = @($nums | Sort-Object)
    $mid = [math]::Floor(($s.Count - 1) / 2)
    if ($s.Count % 2 -eq 1) { return $s[$mid] }
    return [math]::Round(($s[$mid] + $s[$mid + 1]) / 2)
}

function Test-AliveClass([string]$verdict) {
    return ($verdict -in @("WORKING", "SLOW", "RATE_LIMITED(alive)"))
}

if (-not (Test-Path $Path)) {
    Write-Host "== TREND: no telemetry log at '$Path' yet ==" -ForegroundColor Yellow
    Write-Host "Run .\claude-auto.ps1 -Health (or -Auto) to start collecting; analysis needs data." -ForegroundColor DarkGray
    exit 1
}

# Cutoff for window
$cutoff = (Get-Date).AddDays(-$Days)

# ---- Load (streaming: keep only window + last-seen per combo for incidents) ----
# Determine which combos need full history: if -Combo specified, only that one;
# otherwise, any combo that has rows in the window (so incident detection works for visible combos)
$needsFullHistory = @{}
if ($Combo -gt 0) {
    $needsFullHistory[$Combo] = $true
}
# We will populate this dynamically: any combo seen in the window needs full history
$windowComboSet = @{}

$all = @()  # window rows only
$lastSeen = @{}  # combo -> last row (for incident detection, full history)
$fullHistory = @{}  # combo -> all rows (only for combos that need it)
$earliestTs = $null
try {
    $reader = [System.IO.StreamReader]::new($Path)
    while (-not $reader.EndOfStream) {
        $ln = $reader.ReadLine()
        if (-not "$ln".Trim()) { continue }
        try {
            $o = $ln | ConvertFrom-Json
            if ($null -eq $o.combo -or -not $o.ts -or -not $o.verdict) { throw "incomplete" }
            $o | Add-Member -NotePropertyName tsParsed -NotePropertyValue ([datetime]"$($o.ts)") -Force
            $idx = 0
            if (-not [int]::TryParse("$($o.combo)", [ref]$idx)) { $idx = -1 }
            if ($idx -lt 1) { $idx = 0 }  # unattributed -> track as combo 0
            $lastSeen[$idx] = $o

            # Track if this combo appears in the window
            if ($o.tsParsed -ge $cutoff) {
                $all += $o
                $windowComboSet[$idx] = $true
            }

            # Store full history for combos that need it
            if ($needsFullHistory.ContainsKey($idx) -or $windowComboSet.ContainsKey($idx)) {
                if (-not $fullHistory.ContainsKey($idx)) { $fullHistory[$idx] = @() }
                $fullHistory[$idx] += $o
            }
        } catch { $script:corrupt++ }
    }
    $reader.Close()
} catch {
    Write-Host ("== TREND: log unreadable: {0} ==" -f $_.Exception.GetType().Name) -ForegroundColor Red
    exit 1
}

if ($Combo -gt 0) { $all = @($all | Where-Object { $_.combo -eq $Combo }) }
if (-not $all.Count -and $lastSeen.Count -eq 0) {
    Write-Host ("== CC-TREND: no usable rows{0} ==" -f $(if ($script:corrupt) { " ($([int]$script:corrupt) corrupt lines skipped)" } else { "" })) -ForegroundColor Yellow
    exit 0
}
# File order is append order = chronological; do not reorder incidents below.
$window = $all

Write-Host ""
Write-Host ("== CC-TREND: window {0}d, {1}/{2} rows in window{3} ==" -f $Days, $window.Count, $all.Count, $(if ($script:corrupt) { ", $([int]$script:corrupt) corrupt skipped" } else { "" })) -ForegroundColor Cyan

# ---- Per-combo table --------------------------------------------------------
Write-Host "`n-- Per combo --" -ForegroundColor Cyan
Write-Host ("  {0,-4} {1,-11} {2,-26} {3,5} {4,7} {5,8} {6,7} {7,6}  {8}" -f "#", "PROVIDER", "MODEL", "N", "ALIVE%", "MED(ms)", "7D", "LASTOK", "LAST VERDICT") -ForegroundColor DarkGray
# Unattributed-probe note (see the combo-fold in the grouping loop): rows that
# carry no pool slot (doctor probes written before the state file was readable).
$unattrCount = 0
foreach ($r in $window) { $t = 0; if (-not [int]::TryParse("$($r.combo)", [ref]$t) -or $t -lt 1) { $unattrCount++ } }
if ($unattrCount) {
    Write-Host ("  (+{0} unattributed probe(s) in window folded out of this view)" -f $unattrCount) -ForegroundColor DarkGray
}

$byCombo = @{}
foreach ($r in $all) {
    # Combo 0 = cc-doctor probes fired before the state file could be read:
    # real telemetry, but NOT a pool slot. Grouping it used to render a fake
    # dead "#0 MISSING_KEY" row and poison deadNow/incidents. Parse-guard +
    # fold: unattributed rows surface as a note below instead.
    $idx = 0
    if (-not [int]::TryParse("$($r.combo)", [ref]$idx)) { $idx = -1 }
    if ($idx -lt 1) { continue }
    if (-not $byCombo.ContainsKey($idx)) { $byCombo[$idx] = @() }
    $byCombo[$idx] += $r
}

$deadNow = @()
foreach ($idx in ($byCombo.Keys | Sort-Object)) {
    $rows = @($byCombo[$idx])
    $wRows   = @($rows | Where-Object { $_.tsParsed -ge $cutoff })
    $wAlive  = @($wRows | Where-Object { Test-AliveClass "$($_.verdict)" })
    $alivePct = if ($wRows.Count) { [math]::Round(100.0 * $wAlive.Count / $wRows.Count, 0) } else { $null }
    # Pass RAW values; Get-MedianMs coerces defensively (a hand-edited
    # non-numeric ms must degrade, not throw - the [int] cast here would).
    $medMs    = Get-MedianMs (@($wAlive | ForEach-Object { "$($_.ms)" }))
    $last     = $rows[-1]
    $lastOk   = $null
    for ($i = $rows.Count - 1; $i -ge 0; $i--) { if (Test-AliveClass "$($rows[$i].verdict)") { $lastOk = $rows[$i]; break } }

    # 7-day mini-history: '#' alive-only day, '~' mixed, 'x' dead-only, '.' unprobed.
    $spark = ''
    for ($d = 6; $d -ge 0; $d--) {
        $dayStart = (Get-Date).Date.AddDays(-$d); $dayEnd = $dayStart.AddDays(1)
        $dayRows = @($rows | Where-Object { $_.tsParsed -ge $dayStart -and $_.tsParsed -lt $dayEnd })
        if (-not $dayRows.Count) { $spark += '.' }
        else {
            $aDay = @($dayRows | Where-Object { Test-AliveClass "$($_.verdict)" }).Count
            if ($aDay -eq $dayRows.Count) { $spark += '#' } elseif ($aDay -eq 0) { $spark += 'x' } else { $spark += '~' }
        }
    }

    $model = "$($last.model)"; if ($model.Length -gt 26) { $model = $model.Substring(0, 26) }
    $pctStr  = if ($null -ne $alivePct) { "{0}%" -f $alivePct } else { "-" }
    $lastOkS = if ($lastOk) { Format-Age $lastOk.tsParsed } else { "never" }
    $vColor  = "Red"; if (Test-AliveClass "$($last.verdict)") { $vColor = "Green" } elseif ("$($last.verdict)" -eq "QUOTA_EXHAUSTED") { $vColor = "Yellow" }

    Write-Host ("  {0,-4} {1,-11} {2,-26} {3,5} {4,7} {5,8} {6,7} {7,6}" -f $idx, "$($last.provider)", $model, $wRows.Count, $pctStr, $medMs, $spark, $lastOkS) -ForegroundColor $(if ($null -ne $alivePct -and $alivePct -ge 80) { "Gray" } else { "Yellow" }) -NoNewline
    Write-Host ("  {0}" -f $last.verdict) -ForegroundColor $vColor

    if (-not (Test-AliveClass "$($last.verdict)")) { $deadNow += $idx }
}

# ---- Provider rollup ---------------------------------------------------------
Write-Host "`n-- By provider (window) --" -ForegroundColor Cyan
$byProv = @{}
foreach ($r in $window) {
    # Same combo-fold as the per-combo table above: unattributed rows (array-
    # smash artifacts, doctor pre-state-file probes) are real telemetry but not
    # a pool slot - without this guard they leak in here as a permanent ghost
    # "OpenRoute ... 0%" line even after the table learned to fold them.
    $slot = 0
    if (-not [int]::TryParse("$($r.combo)", [ref]$slot) -or $slot -lt 1) { continue }
    if (-not $byProv.ContainsKey("$($r.provider)")) { $byProv["$($r.provider)"] = @() }
    $byProv["$($r.provider)"] += $r
}
foreach ($p in ($byProv.Keys | Sort-Object)) {
    $rows  = @($byProv[$p])
    $alive = @($rows | Where-Object { Test-AliveClass "$($_.verdict)" })
    $medMs = Get-MedianMs (@($alive | ForEach-Object { "$($_.ms)" }))
    $pct   = if ($rows.Count) { [math]::Round(100.0 * $alive.Count / $rows.Count, 0) } else { 0 }
    Write-Host ("  {0,-11} n={1,4}  alive {2,3}%  median {3,6}ms" -f $p, $rows.Count, $pct, $medMs) -ForegroundColor Gray
}

# ---- Incident transitions ----------------------------------------------------
# Build per-combo history for transition detection
# Use fullHistory where available (for -Combo or combos with window rows), else lastSeen only
$byComboHist = @{}
foreach ($idx in $lastSeen.Keys) {
    if ($idx -lt 1) { continue }  # skip unattributed
    if ($fullHistory.ContainsKey($idx)) {
        # Full history available - build transitions
        $byComboHist[$idx] = @($fullHistory[$idx] | Sort-Object { $_.tsParsed })
    } else {
        # Streaming mode: only have last row
        $byComboHist[$idx] = @($lastSeen[$idx])
    }
}

# Report incidents for combos with full history
$hasFullHistory = $false
foreach ($idx in ($byComboHist.Keys | Sort-Object)) {
    $rows = @($byComboHist[$idx])
    if ($rows.Count -lt 2) { continue }
    $hasFullHistory = $true
    $prevVerdict = $null
    foreach ($r in $rows) {
        $curVerdict = "$($r.verdict)"
        if ($prevVerdict -and $curVerdict -ne $prevVerdict) {
            $transition = "{0} -> {1}" -f $prevVerdict, $curVerdict
            Write-Host ("  #{0,-3} {1}  {2}" -f $idx, (Format-Age $r.tsParsed), $transition) -ForegroundColor $(if ($curVerdict -in @("WORKING", "SLOW", "RATE_LIMITED(alive)")) { "Green" } else { "Red" })
        }
        $prevVerdict = $curVerdict
    }
}
if (-not $hasFullHistory) {
    Write-Host "`n-- Recent incidents (streaming mode: last-seen only) --" -ForegroundColor Cyan
    Write-Host "  Full incident history available with -Combo N or for combos in the current window" -ForegroundColor DarkGray
}

if ($deadNow.Count) {
    Write-Host ("`nCurrently dead by last probe: combos {0}" -f (($deadNow | ForEach-Object { "#" + $_ }) -join ", ")) -ForegroundColor Yellow
}
Write-Host ""
exit 0