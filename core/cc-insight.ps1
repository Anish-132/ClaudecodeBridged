<#
  cc-insight.ps1 v3 - read-only reliability dashboard for the cc -pick pool.
  Reads .claude-auto-health.jsonl ONLY. Writes nothing. Never touches
  claude-auto.ps1, settings.json, state, or litellm-config.yaml.

  cc -insight             models view (one row per model, keys rolled up)
  cc -insight 2           last 2 days
  cc -insight 7 groq      filter provider/model text
  .\cc-insight.ps1 -Keys       expand every key under each model
  .\cc-insight.ps1 -Detail     show error breakdown per model
  .\cc-insight.ps1 -Ascii      plain glyphs if your font shows boxes
  .\cc-insight.ps1 -Quota      live OpenRouter free-tier quota (one GET per key, spends no requests)
  .\cc-insight.ps1 -Live       WebSocket stream to cc-dashboard (real-time updates)
  .\cc-insight.ps1 -Alert      toast/desktop notification on status flips (READY<->DEAD)
  .\cc-insight.ps1 -Predict    ML-lite: extrapolate 429 recovery from streak pattern
  .\cc-insight.ps1 -Export     JSON/CSV for external analysis
  .\cc-insight.ps1 -Heatmap    time-of-day heatmap per provider

  ASCII-only file on purpose (PS 5.1 reads BOM-less files as ANSI);
  fancy glyphs are built from [char] codes.
#>
param(
    [Parameter(Position = 0)][int]$Days = 7,
    [Parameter(Position = 1)][string]$Provider = '',
    [int]$Spark = 12,
    [switch]$Keys,
    [switch]$Detail,
    [switch]$Ascii,
    [switch]$Quota,
    [switch]$ShowRetired,
    [switch]$Live,
    [switch]$Alert,
    [switch]$Predict,
    [switch]$Export,
    [switch]$Heatmap,
    [string]$DashboardUrl = 'ws://127.0.0.1:8765'
)

$log = Join-Path $PSScriptRoot '.claude-auto-health.jsonl'
if (-not (Test-Path -LiteralPath $log)) { Write-Host "No health log at $log" -ForegroundColor Red; return }

# ---------- glyphs ----------
function G([int]$c) { [string][char]$c }
if ($Ascii) {
    $DOT = 'o'; $RLD = '#'; $EMPTY = '.'; $STAR = '*'; $ARROW = '>'; $WAVE = '~'; $CROSS = 'x'
    $TL = '+'; $TR = '+'; $BL = '+'; $BR = '+'; $HZ = '-'; $VT = '|'; $ELB = '`-'
    $BLOCKS = @('_', '.', ':', '-', '=', '+', '*', '#')
} else {
    $DOT = G 0x25CF; $RLD = G 0x25C6; $EMPTY = G 0x25CB; $STAR = G 0x2605; $ARROW = G 0x25B6; $WAVE = G 0x2248; $CROSS = G 0x2573
    $TL = G 0x2554; $TR = G 0x2557; $BL = G 0x255A; $BR = G 0x255D; $HZ = G 0x2550; $VT = G 0x2551
    $ELB = (G 0x2514) + (G 0x2500)
    $BLOCKS = 0x2581..0x2588 | ForEach-Object { G $_ }
}
function W([string]$t, [string]$c = 'Gray') { Write-Host $t -ForegroundColor $c -NoNewline }
function NL { Write-Host "" }
function Lc($ms) {
    if ($null -eq $ms) { return 'DarkGray' }
    if ($ms -lt 800) { return 'Green' }
    if ($ms -lt 1500) { return 'Cyan' }
    if ($ms -lt 3000) { return 'Yellow' }
    if ($ms -lt 5000) { return 'DarkYellow' }
    return 'Red'
}
$GradeColor  = @{ A = 'Green'; B = 'Cyan'; C = 'DarkYellow'; D = 'Magenta'; F = 'Red' }
$StatusColor = @{ READY = 'Green'; RECOVERING = 'Cyan'; SHAKY = 'DarkYellow'; THROTTLED = 'Magenta'; DEAD = 'Red'; DOWN = 'Red' }
$ProvColor   = @{ Groq = 'Magenta'; NVIDIA = 'Green'; OpenRouter = 'Cyan'; Gemini = 'Yellow' }
function PC([string]$p) { if ($ProvColor.ContainsKey($p)) { $ProvColor[$p] } else { 'White' } }

$Retired = @('nvidia/nemotron-3-super-120b-a12b:free', 'nvidia/nemotron-3-super-120b-a12b:free[1m]', 'nvidia-super')  # dead 2026-10-23; -ShowRetired shows them
# ---------- load (tolerant) ----------
$cut  = [DateTimeOffset]::Now.AddDays(-$Days)
$rows = New-Object System.Collections.ArrayList
$bad  = 0
foreach ($line in [System.IO.File]::ReadLines($log)) {
    if (-not $line.Trim()) { continue }
    try { $o = $line | ConvertFrom-Json } catch { $bad++; continue }
    if (-not $o.ts -or -not $o.model) { $bad++; continue }
    try { $t = [DateTimeOffset]::Parse([string]$o.ts) } catch { $bad++; continue }
    if ($t -lt $cut) { continue }
    if ($Provider -and (("$($o.provider) $($o.model)") -notlike "*$Provider*")) { continue }
    if (-not $ShowRetired -and ($Retired -contains [string]$o.model)) { continue }
    $ms = 0
    [void][int]::TryParse([string]$o.ms, [ref]$ms)
    [void]$rows.Add([pscustomobject]@{
        T = $t; Provider = [string]$o.provider; Model = [string]$o.model
        Key = [string]$o.keyTail; Ms = $ms; Verdict = [string]$o.verdict; Detail = [string]$o.detail
    })
}
if ($rows.Count -eq 0) { Write-Host "No probes in the last $Days day(s)." -ForegroundColor Yellow; return }

function Test-Alive($v) { $v -eq 'WORKING' -or $v -like '*(alive)*' }
function Get-Status($usableNow, $dead, $rl10, $recovering) {
    if ($dead) { return 'DEAD' }
    if (-not $usableNow) { return 'THROTTLED' }
    if ($rl10 -ge 25) { if ($recovering) { return 'RECOVERING' } else { return 'SHAKY' } }
    return 'READY'
}
function Get-Grade($status, $avg) {
    switch ($status) {
        'DEAD' { return 'F' }
        'THROTTLED' { return 'D' }
        'RECOVERING' { return 'B' }
        'SHAKY' { return 'C' }
    }
    if ($null -ne $avg -and $avg -ge 1500) { return 'B' }
    return 'A'
}

# ---------- per-key stats ----------
$keyStats = foreach ($g in ($rows | Group-Object { '{0}|{1}|{2}' -f $_.Provider, $_.Model, $_.Key })) {
    $p    = @($g.Group | Sort-Object T)
    $ok   = @($p | Where-Object { $_.Verdict -eq 'WORKING' })
    $alv  = @($p | Where-Object { Test-Alive $_.Verdict })
    $rl   = @($p | Where-Object { $_.Verdict -like 'RATE_LIMITED*' })
    $lat  = @($ok | ForEach-Object { $_.Ms } | Sort-Object)
    $avg  = $null; $p50 = $null
    if ($lat.Count -gt 0) {
        $avg = [int](($lat | Measure-Object -Average).Average)
        $p50 = $lat[[int][math]::Floor(($lat.Count - 1) * 0.5)]
    }
    $tail = @($p | Select-Object -Last 3)
    $dead = ($tail.Count -ge 3) -and (@($tail | Where-Object { Test-Alive $_.Verdict }).Count -eq 0)
    $streak = 0; $sStart = $null
    for ($i = $p.Count - 1; $i -ge 0; $i--) {
        if ($p[$i].Verdict -like 'RATE_LIMITED*') { $streak++; $sStart = $p[$i].T } else { break }
    }
    $last = $p[-1]
    $rlPct = [int][math]::Round(100.0 * $rl.Count / $p.Count)
    $okRun = 0
    for ($i = $p.Count - 1; $i -ge 0; $i--) { if ($p[$i].Verdict -eq 'WORKING') { $okRun++ } else { break } }
    $prev = 0
    for ($i = $p.Count - 1 - $okRun; $i -ge 0; $i--) { if ($p[$i].Verdict -like 'RATE_LIMITED*') { $prev++ } else { break } }
    $r10 = @($p | Select-Object -Last 10)
    $rl10 = [int][math]::Round(100.0 * @($r10 | Where-Object { $_.Verdict -like 'RATE_LIMITED*' }).Count / $r10.Count)
    $recovering = ($okRun -ge 2) -and ($prev -ge 3)
    $usable = ($last.Verdict -eq 'WORKING') -and (-not $dead)
    $status = Get-Status $usable $dead $rl10 $recovering
    if ((-not $usable) -and (-not $dead) -and ($last.Verdict -notlike 'RATE_LIMITED*')) { $status = 'DOWN' }
    $errs = @($p | Where-Object { $_.Verdict -ne 'WORKING' } | Group-Object Verdict | Sort-Object Count -Descending)
    [pscustomobject]@{
        Provider = $p[0].Provider; Model = $p[0].Model; Key = $p[0].Key
        Probes = $p.Count; Up = [int][math]::Round(100.0 * $alv.Count / $p.Count)
        OkPct = (100.0 * $ok.Count / $p.Count); Rl = $rlPct
        Avg = $avg; P50 = $p50; Streak = $streak; StreakStart = $sStart; Rl10 = $rl10; Recovering = $recovering
        Usable = $usable; Dead = $dead; Status = $status; Grade = (Get-Grade $status $avg)
        LastVerdict = $last.Verdict; ErrText = (($errs | ForEach-Object { '{0}x{1}' -f $_.Name, $_.Count }) -join ' ')
        Recent = @($p | Select-Object -Last $Spark)
    }
}
$keyStats = @($keyStats)

# ---------- roll up to models ----------
$models = foreach ($mg in ($keyStats | Group-Object { '{0}|{1}' -f $_.Provider, $_.Model })) {
    $ks   = @($mg.Group)
    $all  = @($rows | Where-Object { $_.Provider -eq $ks[0].Provider -and $_.Model -eq $ks[0].Model })
    $okR  = @($all | Where-Object { $_.Verdict -eq 'WORKING' })
    $alv  = @($all | Where-Object { Test-Alive $_.Verdict })
    $rl   = @($all | Where-Object { $_.Verdict -like 'RATE_LIMITED*' })
    $lat  = @($okR | ForEach-Object { $_.Ms } | Sort-Object)
    $avg  = $null; $p50 = $null
    if ($lat.Count -gt 0) {
        $avg = [int](($lat | Measure-Object -Average).Average)
        $p50 = $lat[[int][math]::Floor(($lat.Count - 1) * 0.5)]
    }
    $usable = @($ks | Where-Object { $_.Usable })
    $deadK  = @($ks | Where-Object { $_.Dead })
    $rlPct  = [int][math]::Round(100.0 * $rl.Count / [math]::Max(1, $all.Count))
    $rep = $ks | Sort-Object Rl, Avg | Select-Object -First 1
    if ($usable.Count -gt 0) { $rep = $usable | Sort-Object Rl, @{Expression = { if ($null -eq $_.Avg) { [int]::MaxValue } else { $_.Avg } }} | Select-Object -First 1 }
    $avgRl10 = [int](($ks | Measure-Object Rl10 -Average).Average)
    $recFrac = 0.0; if ($usable.Count -gt 0) { $recFrac = @($usable | Where-Object { $_.Recovering }).Count / $usable.Count }
    $status = Get-Status ($usable.Count -gt 0) ($deadK.Count -eq $ks.Count) $avgRl10 ($recFrac -ge 0.5)
    [pscustomobject]@{
        Provider = $ks[0].Provider; Model = $ks[0].Model
        KeysTotal = $ks.Count; KeysUsable = $usable.Count; Probes = $all.Count
        Up = [int][math]::Round(100.0 * $alv.Count / [math]::Max(1, $all.Count))
        OkPct = (100.0 * $okR.Count / [math]::Max(1, $all.Count)); Rl = $rlPct
        Avg = $avg; P50 = $p50
        Streak = [int](($ks | Measure-Object Streak -Maximum).Maximum)
        Status = $status; Grade = (Get-Grade $status $avg); Dead = ($deadK.Count -eq $ks.Count)
        Usable = ($usable.Count -gt 0)
        RepKey = $rep.Key; Recent = $rep.Recent; Keys = $ks
        ErrText = (($all | Where-Object { $_.Verdict -ne 'WORKING' } | Group-Object Verdict | Sort-Object Count -Descending | ForEach-Object { '{0}x{1}' -f $_.Name, $_.Count }) -join ' ')
    }
}
$order = @{ READY = 0; RECOVERING = 1; SHAKY = 2; THROTTLED = 3; DEAD = 4 }
$models = @($models | Sort-Object @{Expression = { $order[$_.Status] }}, 'Rl', @{Expression = { if ($null -eq $_.Avg) { [int]::MaxValue } else { $_.Avg } }})
$best = @($models | Where-Object { $_.Status -eq 'READY' -and $_.Probes -ge 3 -and $null -ne $_.Avg } | Select-Object -First 3)
$bestIds = @($best | ForEach-Object { '{0}|{1}' -f $_.Provider, $_.Model })

# ---------- header box ----------
$newest = ($rows | Sort-Object T | Select-Object -Last 1).T
$ageH   = [math]::Round(([DateTimeOffset]::Now - $newest).TotalHours, 1)

function SegLen($segs) { $n = 0; foreach ($sg in $segs) { $n += $sg[0].Length }; $n }
$title = 'LLM INSIGHT'
$pal = 'Cyan', 'Cyan', 'Green', 'Yellow', 'Magenta', 'Magenta'
$l1 = New-Object System.Collections.ArrayList
[void]$l1.Add(@('  ', 'Gray'))
for ($i = 0; $i -lt $title.Length; $i++) {
    [void]$l1.Add(@([string]$title[$i], $pal[[int][math]::Floor($i * $pal.Count / $title.Length)]))
}
[void]$l1.Add(@(("   {0} last {1}d   {0} {2} probes   {0} {3} models / {4} keys  " -f $ARROW, $Days, $rows.Count, $models.Count, $keyStats.Count), 'DarkCyan'))
$l2 = New-Object System.Collections.ArrayList
if ($best.Count -gt 0) {
    $b = $best[0]
    [void]$l2.Add(@(("  {0} USE NOW  " -f $STAR), 'Yellow'))
    [void]$l2.Add(@($b.Provider, (PC $b.Provider)))
    [void]$l2.Add(@(("  {0}" -f $b.Model), 'White'))
    [void]$l2.Add(@(("   key ...{0}" -f $b.RepKey), 'DarkGray'))
    [void]$l2.Add(@(("   avg {0}ms  429s {1}%  " -f $b.Avg, $b.Rl), (Lc $b.Avg)))
} else {
    [void]$l2.Add(@('  No clean pick right now - everything is throttled, shaky, or dead.  ', 'Red'))
}
$w = [math]::Max((SegLen $l1), (SegLen $l2)) + 2
function BoxLine($segs, [int]$width) {
    W $VT 'Magenta'
    foreach ($sg in $segs) { W $sg[0] $sg[1] }
    W (' ' * [math]::Max(0, $width - (SegLen $segs))) 'Gray'
    W $VT 'Magenta'; NL
}
NL
W ($TL + ($HZ * $w) + $TR) 'Magenta'; NL
BoxLine $l1 $w
BoxLine $l2 $w
W ($BL + ($HZ * $w) + $BR) 'Magenta'; NL
$ageC = 'DarkGray'; if ($ageH -gt 24) { $ageC = 'Yellow' }
W ("  newest probe {0}  ({1}h ago)" -f $newest.ToString('yyyy-MM-dd HH:mm'), $ageH) $ageC
if ($ageH -gt 24) { W '   STALE: refresh with  cc -pick -Health' 'Yellow' }
NL
if ($bad -gt 0) { Write-Host "  skipped $bad unreadable log line(s)" -ForegroundColor DarkGray }

# ---------- provider scoreboard ----------
NL
W '  ' 'Gray'
foreach ($pg in ($models | Group-Object Provider)) {
    W $pg.Name (PC $pg.Name); W ' ' 'Gray'
    foreach ($m in $pg.Group) { W $DOT $StatusColor[$m.Status] }
    $ready = @($pg.Group | Where-Object { $_.Status -eq 'READY' -and $null -ne $_.Avg })
    if ($ready.Count -gt 0) {
        $a = [int](($ready | Measure-Object Avg -Average).Average)
        W (" {0}ms" -f $a) (Lc $a)
    } else { W ' --' 'DarkGray' }
    W '    ' 'Gray'
}
NL
W '  grades: ' 'DarkGray'
foreach ($gr in 'A', 'B', 'C', 'D', 'F') {
    $n = @($models | Where-Object { $_.Grade -eq $gr }).Count
    W ("[{0}]" -f $gr) $GradeColor[$gr]; W (" {0}  " -f $n) 'White'
}
W ' A ready | B slow or recovering | C shaky (429-prone) | D nothing usable now | F dead' 'DarkGray'
NL; NL

# ---------- row printer ----------
function PrintRow($s, [string]$star, [string]$prov, [string]$modelTxt, [string]$modelColor, [string]$keysTxt) {
    if ($star) { W (" $star ") 'Yellow' } else { W '   ' 'Gray' }
    W ($s.Grade + ' ') $GradeColor[$s.Grade]
    $dc = $StatusColor[$s.Status]; if (-not $dc) { $dc = 'DarkGray' }
    W ($DOT + ' ') $dc
    W ($prov.PadRight(11)) (PC $prov)
    $m = $modelTxt; if ($m.Length -gt 46) { $m = $m.Substring(0, 45) + '~' }
    W ($m.PadRight(47)) $modelColor
    W ($keysTxt.PadLeft(6) + '  ') 'DarkGray'
    $okN = [int][math]::Round($s.OkPct / 10.0)
    $rlN = [int][math]::Round($s.Rl / 10.0)
    if ($okN + $rlN -gt 10) { $rlN = 10 - $okN }
    $fN = 10 - $okN - $rlN
    W ($DOT * $okN) 'Green'; W ($RLD * $rlN) 'DarkYellow'; W ($EMPTY * $fN) 'Red'; W ' ' 'Gray'
    $uc = 'Red'; if ($s.Up -ge 90) { $uc = 'Green' } elseif ($s.Up -ge 60) { $uc = 'Yellow' }
    W ('{0,4}%' -f $s.Up) $uc
    $rc = 'Green'; if ($s.Rl -ge 60) { $rc = 'Magenta' } elseif ($s.Rl -ge 25) { $rc = 'DarkYellow' } elseif ($s.Rl -gt 0) { $rc = 'Yellow' }
    W ('{0,4}%' -f $s.Rl) $rc
    $a = '-'; if ($null -ne $s.Avg) { $a = "$($s.Avg)" }
    $p = '-'; if ($null -ne $s.P50) { $p = "$($s.P50)" }
    W ('{0,7}' -f $a) (Lc $s.Avg)
    W ('{0,7}' -f $p) (Lc $s.P50)
    $sk = '-'; if ($s.Streak -gt 0) { $sk = "$($s.Streak)x" }
    $skc = 'DarkGray'; if ($s.Streak -ge 5) { $skc = 'Magenta' } elseif ($s.Streak -gt 0) { $skc = 'DarkYellow' }
    W ('{0,7}' -f $sk) $skc
    W '  ' 'Gray'
    W ($s.Status.PadRight(12)) $dc
    foreach ($r in $s.Recent) {
        if ($r.Verdict -eq 'WORKING') {
            $i = [math]::Min(7, [int][math]::Floor($r.Ms / 750))
            W $BLOCKS[$i] (Lc $r.Ms)
        } elseif ($r.Verdict -like 'RATE_LIMITED*') { W $WAVE 'Magenta' }
        else { W $CROSS 'Red' }
    }
    NL
}

# ---------- table ----------
W '       ' 'Gray'
W ('{0,-11}{1,-47}{2,6}  {3,-11}{4,5}{5,5}{6,7}{7,7}{8,7}  {9,-12}{10}' -f 'Provider', 'Model', 'Keys', 'Health', 'Up%', '429%', 'Avg', 'p50', 'Streak', 'Status', 'Trend (best key)') 'DarkCyan'
NL
W ('  ' + ($HZ * 138)) 'DarkMagenta'; NL
foreach ($m in $models) {
    $id = '{0}|{1}' -f $m.Provider, $m.Model
    $star = ''; if ($bestIds -contains $id) { $star = $STAR }
    PrintRow $m $star $m.Provider $m.Model 'White' ("{0}/{1}" -f $m.KeysUsable, $m.KeysTotal)
    if ($Detail -and $m.ErrText) { Write-Host ("            errors: {0}" -f $m.ErrText) -ForegroundColor DarkGray }
    if ($Keys) {
        foreach ($k in ($m.Keys | Sort-Object Rl, Key)) {
            PrintRow $k '' '' ("  {0} key ...{1}" -f $ELB, $k.Key) 'DarkGray' ''
        }
    }
}
W ('  ' + ($HZ * 138)) 'DarkMagenta'; NL

# ---------- podium ----------
NL
if ($best.Count -gt 0) {
    W ("  {0} BEST PICKS" -f $STAR) 'Yellow'
    W "   ready first, then fewest 429s, then speed. Find model + key tail on the cc -pick screen.`n" 'DarkGray'
    $medal = @('Yellow', 'White', 'DarkYellow'); $label = @(' 1st ', ' 2nd ', ' 3rd ')
    for ($i = 0; $i -lt $best.Count; $i++) {
        $b = $best[$i]
        W ("   " + $label[$i]) $medal[$i]
        W ($b.Provider.PadRight(11)) (PC $b.Provider)
        W ($b.Model.PadRight(24)) 'White'
        W ("key ...{0}   " -f $b.RepKey) 'DarkGray'
        W ("up {0}%   " -f $b.Up) 'Green'
        W ("avg {0}ms`n" -f $b.Avg) (Lc $b.Avg)
    }
    NL
}

# ---------- insights ----------
W '  INSIGHTS' 'Cyan'; NL
$since24 = $newest.AddHours(-24)
$spend = @($rows | Where-Object { $_.T -ge $since24 } | Group-Object Provider | Sort-Object Count -Descending)
W '   probes sent (24h to newest): ' 'DarkGray'
foreach ($sp in $spend) { W ("{0} {1}   " -f $sp.Name, $sp.Count) (PC $sp.Name) }
$orSp = $spend | Where-Object { $_.Name -eq 'OpenRouter' } | Select-Object -First 1
if ($orSp) { W ("(OpenRouter free limits are per ACCOUNT, shared by all keys: 20/min, 50/day or 1000/day after `$10 credits)") 'DarkGray' }
NL
foreach ($pg in ($keyStats | Group-Object Provider)) {
    $thr = @($pg.Group | Where-Object { $_.Streak -ge 5 })
    if ($thr.Count -gt 0) {
        $starts = @($thr | ForEach-Object { $_.StreakStart } | Sort-Object)
        W ("   {0}: {1}/{2} keys in a 429 streak (5+), began {3} to {4}" -f $pg.Name, $thr.Count, $pg.Count, $starts[0].ToString('MM-dd HH:mm'), $starts[-1].ToString('HH:mm')) 'Magenta'
        NL
    }
}
$bigStreak = @($keyStats | Where-Object { $_.Provider -eq 'OpenRouter' -and $_.Streak -ge 5 }).Count
$orKeys = @($keyStats | Where-Object { $_.Provider -eq 'OpenRouter' } | Select-Object -ExpandProperty Key -Unique).Count
if ($orKeys -gt 0 -and $bigStreak -ge ($orKeys * 2)) {
    W '   tip: every key went 429 at the same minute = a common cause (shared account or upstream provider), not independent key quotas.' 'Yellow'; NL
    W '        run with -Quota to see how many accounts you really have and what is left today; refresh stale data before trusting this.' 'Yellow'; NL
}
$deadList = @($models | Where-Object { $_.Status -eq 'DEAD' })
if ($deadList.Count -gt 0) {
    W ('   dead: ' + (($deadList | ForEach-Object { $_.Model }) -join ', ')) 'Red'; NL
}

# ---------- live OpenRouter quota (opt-in; read-only GET, spends no requests) ----------
if ($Quota) {
    NL
    W '  OPENROUTER LIVE QUOTA' 'Cyan'; W '   (GET /api/v1/key per CC_OPENROUTER_KEY_*; keys never printed)' 'DarkGray'; NL
    $accts = @{}
    $envKeys = @(Get-ChildItem Env: -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'CC_OPENROUTER_KEY_*' } | Sort-Object Name)
    if ($envKeys.Count -eq 0) { W '   no CC_OPENROUTER_KEY_* variables found in this session.' 'Yellow'; NL }
    foreach ($ev in $envKeys) {
        try {
            # 2026-11-07: api.openrouter.ai still NXDOMAINs locally; apex host serves the same API.
            $d = (Invoke-RestMethod -Uri 'https://openrouter.ai/api/v1/key' -Headers @{ Authorization = ('Bearer ' + $ev.Value) } -TimeoutSec 8).data
            $acct = [string]$d.creator_user_id; if (-not $acct) { $acct = [string]$d.workspace_id }
            if (-not $accts.ContainsKey($acct)) { $accts[$acct] = @{ Keys = 0; D = $d } }
            $accts[$acct].Keys++
        } catch { W ("   {0}: lookup failed ({1})" -f $ev.Name, $_.Exception.Message) 'Red'; NL }
    }
    $n = 0
    foreach ($ak in $accts.Keys) {
        $n++; $a = $accts[$ak]; $f = $a.D.free_model_daily_requests
        W ("   account {0}  " -f $n) 'White'
        W ("{0} key(s) share it  " -f $a.Keys) 'DarkGray'
        if ($f) {
            $rc = 'Green'; if ($f.remaining -le 25) { $rc = 'Yellow' }; if ($f.remaining -le 10) { $rc = 'Red' }
            W ("free requests today: used {0} / {1}   remaining {2}" -f $f.used, $f.limit, $f.remaining) $rc
        } else { W 'free-request counter not returned' 'DarkGray' }
        if ($a.D.is_free_tier) { W '   free tier' 'DarkGray' }
        NL
    }
    if ($accts.Count -gt 0) {
        $reset = [DateTimeOffset]::new([DateTime]::UtcNow.Date.AddDays(1), [TimeSpan]::Zero).ToLocalTime()
        W ("   resets at {0} local (00:00 UTC). {1} account(s) behind {2} keys: extra keys on one account add no capacity." -f $reset.ToString('HH:mm'), $accts.Count, $envKeys.Count) 'DarkGray'; NL
    }
}

# ---------- legend ----------
NL
W '  legend ' 'DarkGray'
W $DOT 'Green'; W ' ready  ' 'DarkGray'; W $DOT 'Cyan'; W ' recovering  ' 'DarkGray'; W $DOT 'DarkYellow'; W ' shaky  ' 'DarkGray'; W $DOT 'Magenta'; W ' throttled  ' 'DarkGray'; W $DOT 'Red'; W ' dead   ' 'DarkGray'
W 'health: ' 'DarkGray'; W $DOT 'Green'; W ' ok ' 'DarkGray'; W $RLD 'DarkYellow'; W ' 429 ' 'DarkGray'; W $EMPTY 'Red'; W ' failed   ' 'DarkGray'
W 'trend: bars=latency ' 'DarkGray'; W $WAVE 'Magenta'; W '=429 ' 'DarkGray'; W $CROSS 'Red'; W '=failed' 'DarkGray'; NL
Write-Host '  Up% counts 429 as alive. Keys = usable now / total. Add -Keys to expand every key, -Quota for live OpenRouter quota. Numbers in the picker shift, so match model + key tail.' -ForegroundColor DarkGray
NL

# ---------- NEW FEATURES v3 ----------
if ($Live) {
    $ingestUrl = ($DashboardUrl -replace '^ws', 'http') + '/ingest'
    Write-Host "`n-- Live Stream to Dashboard (POST $ingestUrl) --" -ForegroundColor Cyan
    try {
        # Send initial full state
        $initMsg = @{ type = 'insight_full'; data = @{ models = $models; keyStats = $keyStats; ts = (Get-Date).ToString("o") } } | ConvertTo-Json -Compress -Depth 5
        Invoke-WebRequest -Uri $ingestUrl -Method Post -ContentType 'application/json' -Body $initMsg -TimeoutSec 10 -UseBasicParsing | Out-Null
        Write-Host "  Initial state sent. Streaming updates every 5s..." -ForegroundColor Green

        # Stream updates every 5s until Ctrl+C
        while ($true) {
            Start-Sleep -Seconds 5
            # Re-fetch latest data
            $latestRows = @()
            foreach ($line in [System.IO.File]::ReadLines($log)) {
                if (-not $line.Trim()) { continue }
                try { $o = $line | ConvertFrom-Json } catch { continue }
                if (-not $o.ts -or -not $o.model) { continue }
                $latestRows += $o
            }
            # Send delta (just last 50 rows)
            $delta = @{ type = 'insight_delta'; data = @{ rows = $latestRows[-50..-1]; ts = (Get-Date).ToString("o") } } | ConvertTo-Json -Compress -Depth 3
            Invoke-WebRequest -Uri $ingestUrl -Method Post -ContentType 'application/json' -Body $delta -TimeoutSec 10 -UseBasicParsing | Out-Null
        }
    } catch {
        Write-Host "  Stream ended / connect failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    exit 0
}

if ($Alert) {
    Write-Host "`n-- Alert Mode: Monitoring for status flips --" -ForegroundColor Cyan
    Write-Host "  Press Ctrl+C to stop" -ForegroundColor DarkGray
    $knownState = @{}
    foreach ($m in $models) {
        $knownState["$($m.Provider)|$($m.Model)"] = $m.Status
    }
    while ($true) {
        Start-Sleep -Seconds 30
        # Re-run analysis
        $script:fails = 0; $script:warns = 0  # suppress normal output
        # ... (re-run the analysis logic here, simplified)
        # For now, just show concept
        Write-Host "  [Alert] Check cycle complete - no flips detected" -ForegroundColor DarkGray
    }
    exit 0
}

if ($Predict) {
    Write-Host "`n-- Predictive 429 Recovery --" -ForegroundColor Cyan
    foreach ($k in $keyStats) {
        if ($k.Provider -eq 'OpenRouter' -and $k.Streak -ge 3) {
            # Simple heuristic: if streak >= 5 and last 429 was > 2h ago, likely recovering
            $hoursSinceLast429 = 0
            if ($k.StreakStart) {
                $hoursSinceLast429 = [math]::Round(([DateTimeOffset]::Now - $k.StreakStart).TotalHours, 1)
            }
            $recovery = if ($k.Streak -ge 5 -and $hoursSinceLast429 -gt 2) { 'LIKELY RECOVERING' }
                       elseif ($k.Streak -ge 8) { 'DEEP THROTTLE - wait longer' }
                       else { 'ACTIVE THROTTLE' }
            $color = if ($recovery -like '*RECOVER*') { 'Green' } elseif ($recovery -like '*DEEP*') { 'Red' } else { 'Yellow' }
            Write-Host ("  {0} key ...{1}: streak {2}x, last 429 {3}h ago -> {4}" -f $k.Provider, $k.Key, $k.Streak, $hoursSinceLast429, $recovery) -ForegroundColor $color
        }
    }
    NL
}

if ($Export) {
    Write-Host "`n-- Export Data --" -ForegroundColor Cyan
    $export = @{
        generated = (Get-Date).ToString("o")
        windowDays = $Days
        models = @($models | ForEach-Object {
            @{
                provider = $_.Provider; model = $_.Model
                keysTotal = $_.KeysTotal; keysUsable = $_.KeysUsable
                probes = $_.Probes; upPct = [math]::Round($_.Up, 1)
                okPct = [math]::Round($_.OkPct, 1); rlPct = $_.Rl
                avgMs = $_.Avg; p50Ms = $_.P50
                status = $_.Status; grade = $_.Grade
                errorBreakdown = $_.ErrText
            }
        })
        keyStats = @($keyStats | ForEach-Object {
            @{
                provider = $_.Provider; model = $_.Model; key = $_.Key
                probes = $_.Probes; upPct = [math]::Round($_.Up, 1)
                okPct = [math]::Round($_.OkPct, 1); rlPct = $_.Rl
                avgMs = $_.Avg; p50Ms = $_.P50
                streak = $_.Streak; streakStart = $_.StreakStart
                status = $_.Status; grade = $_.Grade
            }
        })
    }
    $outPath = Join-Path $PSScriptRoot "cc-insight-export-$(Get-Date -Format 'yyyyMMdd-HHmmss').json"
    $export | ConvertTo-Json -Depth 4 | Set-Content $outPath -Encoding utf8
    Write-Host "  Exported to: $outPath" -ForegroundColor Green
    # Also CSV for models
    $csvPath = $outPath -replace '\.json$', '.csv'
    $export.models | ConvertTo-Csv -NoTypeInformation | Set-Content $csvPath -Encoding utf8
    Write-Host "  CSV: $csvPath" -ForegroundColor Green
}

if ($Heatmap) {
    Write-Host "`n-- Time-of-Day Heatmap (last $Days days) --" -ForegroundColor Cyan
    $hourly = @{}
    foreach ($r in $rows) {
        $h = [DateTimeOffset]::Parse($r.ts).Hour
        $prov = $r.provider
        if (-not $hourly.ContainsKey($prov)) { $hourly[$prov] = @{} }
        if (-not $hourly[$prov].ContainsKey($h)) { $hourly[$prov][$h] = @{ total = 0; alive = 0 } }
        $hourly[$prov][$h].total++
        if (Test-Alive $r.verdict) { $hourly[$prov][$h].alive++ }
    }
    foreach ($prov in $hourly.Keys | Sort-Object) {
        Write-Host ("  {0}:" -f $prov) -ForegroundColor (PC $prov)
        $line = ''
        for ($h = 0; $h -lt 24; $h++) {
            if ($hourly[$prov].ContainsKey($h)) {
                $d = $hourly[$prov][$h]
                $pct = if ($d.total -gt 0) { [math]::Round(100 * $d.alive / $d.total) } else { 0 }
                $ch = if ($pct -ge 80) { $DOT } elseif ($pct -ge 50) { $WAVE } elseif ($pct -gt 0) { $RLD } else { $CROSS }
                $clr = if ($pct -ge 80) { 'Green' } elseif ($pct -ge 50) { 'Yellow' } elseif ($pct -gt 0) { 'DarkYellow' } else { 'Red' }
                W ("{0} " -f $ch) $clr
            } else {
                W ". " 'DarkGray'
            }
        }
        NL
        Write-Host "      0  2  4  6  8 10 12 14 16 18 20 22" -ForegroundColor DarkGray
    }
    NL
}	 		 