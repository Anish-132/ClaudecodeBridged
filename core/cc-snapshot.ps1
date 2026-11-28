# cc-snapshot.ps1
# Local disaster-recovery snapshots for this tooling folder.
#
# WHY: this folder holds DAYS of painful iteration (masterprompt v10.3-10.7:
# the whole free-routing stack was built through dead ends and hard-won
# fixes), it is NOT a git repo, and it lives on ONE laptop's SSD. The operator
# has prior data-loss history (2.85GiB git bloat + blackout corruption on the
# HP era). If this drive dies, the routing stack dies with it.
#
# SAFETY MODEL - DENY-ALL ALLOWLIST: only explicitly named files are copied.
# Everything else (.env with its 8 legacy secrets, settings.json with the live
# token, state/log/snapshot runtime artifacts) is excluded BY CONSTRUCTION -
# there is no pattern-matching to get wrong, no glob to over-match. A backup
# of this folder must never be able to leak credentials, so it never even
# reads the secret files.
#
# WHAT A SNAPSHOT DOES NOT CONTAIN: keys (by design above). Full rebuild steps
# - including WHICH env var names to refill and from where - live in
# REBUILD.md, which IS snapshotted.
#
# Usage:
#   .\cc-snapshot.ps1            -> create timestamped zip in backups\, keep newest 8
#   .\cc-snapshot.ps1 -List      -> show existing snapshots + sizes
#   .\cc-snapshot.ps1 -Register  -> weekly task, Sunday 04:07 (same catch-up semantics)
#   .\cc-snapshot.ps1 -Unregister
# Exit codes: 0 ok, 1 failure.

param(
    [switch]$List,
    [switch]$Register,
    [switch]$Unregister
)

$taskName     = 'CC-Weekly-Snapshot'
$backupDir    = Join-Path $PSScriptRoot 'backups'
$keepCount    = 8
$rootDir      = Split-Path $PSScriptRoot  # P:\ClaudeCode-Setup (parent of core/)

# THE ALLOWLIST - add a file here ONLY after confirming it contains zero
# credential material. When in doubt, leave it out.
# 2026-08-26: docs\FINAL-SUMMARY.txt / docs\OVERNIGHT-SUMMARY.txt moved from
# this list into $allowDirs' docs\ entry (whole-subtree coverage, incl. the
# overnight-* report folders that were previously dying with the drive).
$allowlist = @(
    'CLAUDE.md',
    'REBUILD.md',
    'core\claude-auto.ps1',
    'cc-doctor.ps1',
    'cc-trend.ps1',
    'core\cc-nightly.ps1',
    'core\cc-snapshot.ps1',
    'cc-statusline.js',
    'litellm-config.yaml',
    'config.template.json',
    'core\cc-bridge.ps1',
    'utilities\Generate-LiteLLMConfig.ps1',
    'radar\model-radar.py',
    'radar\test_model_radar.py',
    'radar\radar-task-run.cmd'
)

# Directory allowlist - whole subtrees copied verbatim, same deny-all
# philosophy: NAMED ROOTS only, no patterns, no parent dirs. Each root was
# walked with credential-pattern grep before admission (2026-08-26: sk-or-v1 /
# gsk_ / nvapi- / PEM headers; only hits were tools\operator_suite's own FAKE
# test fixtures). NEVER add '.' or any root that contains .env, settings.json,
# or state/telemetry files - those stay excluded BY CONSTRUCTION. Note
# .claude\agents/.claude\skills deliberately EXCLUDE .claude itself:
# settings.local.json is not snapshot material.
$allowDirs = @(
    'docs',
    'tools\operator_suite',
    '.claude\agents',
    '.claude\skills'
)

if ($List) {
    if (-not (Test-Path $backupDir)) { Write-Host "no backups yet ($backupDir)" -ForegroundColor DarkGray; exit 0 }
    Get-ChildItem $backupDir -Filter 'cc-setup-*.zip' | Sort-Object Name -Descending | ForEach-Object {
        Write-Host ("{0}  {1,8:N0} KB" -f $_.Name, ($_.Length / 1KB)) -ForegroundColor Gray
    }
    exit 0
}

if ($Register -or $Unregister) {
    $action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
               -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At '04:07'
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
                -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    if ($Register) {
        # S4U principal + -Force (idempotent) - mirrors cc-nightly.ps1.
        # Plural flag name: -AllowStartIfOnBattery does not exist.
        $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType S4U -RunLevel Limited
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings `
            -Description 'Weekly local snapshot of CC tooling (allowlist-based, secret-free)' -Force | Out-Null
        Write-Host "[ OK ] '$taskName' registered: Sundays 04:07 (+catch-up on next wake)" -ForegroundColor Green
    } else {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Host "[ OK ] '$taskName' removed (if it existed)." -ForegroundColor Green
    }
    exit 0
}

# ===== CREATE SNAPSHOT ======================================================
$missing = @($allowlist | Where-Object { -not (Test-Path (Join-Path $rootDir $_)) })
$fails = 0
foreach ($m in $missing) { Write-Host "[WARN] allowlisted file not present (skipped): $m" -ForegroundColor Yellow }

if (-not (Test-Path $backupDir)) { New-Item -ItemType Directory -Path $backupDir | Out-Null }
$stamp   = Get-Date -Format 'yyyyMMdd-HHmmss'
$staging = Join-Path $env:TEMP ("cc-snap-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $staging | Out-Null

$copied = 0
foreach ($f in $allowlist) {
    $src = Join-Path $rootDir $f
    if (Test-Path $src) {
        try {
            $dest = Join-Path $staging $f
            $destDir = Split-Path $dest -Parent
            if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
            Copy-Item $src $dest -ErrorAction Stop; $copied++ } catch { Write-Host "[FAIL] copy: $f" -ForegroundColor Red; $fails++ }
    }
}
# Directory allowlist: copy each named subtree file-by-file so $copied stays a
# true staged-file count (the zip verification below compares entry count
# against it) and one unreadable file degrades to [FAIL] for THAT file only.
foreach ($d in $allowDirs) {
    $srcRoot = Join-Path $rootDir $d
    if (-not (Test-Path $srcRoot)) { Write-Host "[WARN] allowlisted dir not present (skipped): $d" -ForegroundColor Yellow; continue }
    $rootLen = (Get-Item $srcRoot).FullName.Length
    # Build artifacts are content-free: exclude interpreter caches outright
    # (first dir-walk shipped two .pyc files before this filter existed).
    $dirFiles = @(Get-ChildItem $srcRoot -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '\\(__pycache__|\.pytest_cache)\\' })
    foreach ($f in $dirFiles) {
        $rel = $f.FullName.Substring($rootLen).TrimStart('\')
        try {
            $dest = Join-Path (Join-Path $staging $d) $rel
            $destDir = Split-Path $dest -Parent
            if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
            Copy-Item $f.FullName $dest -ErrorAction Stop; $copied++
        } catch { Write-Host ("[FAIL] copy: {0}\{1}" -f $d, $rel) -ForegroundColor Red; $fails++ }
    }
}
if (-not $copied) {
    Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue   # no leaked GUID dirs
    Write-Host '[FAIL] nothing copied - aborting (no empty zip).' -ForegroundColor Red; exit 1
}

$zip = Join-Path $backupDir ("cc-setup-" + $stamp + ".zip")
try { Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $zip -Force -ErrorAction Stop } catch {
    Write-Host ("[FAIL] compress: {0}" -f $_.Exception.Message) -ForegroundColor Red
    Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
    exit 1
}
Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue

# Verify the zip is readable and non-trivial before declaring success.
# Explicit assembly load: bare PS 5.1 lacks it until Compress-Archive happens
# to load the module - do not depend on that side effect's ordering.
Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
$ok = $false
try {
    $z = [System.IO.Compression.ZipFile]::OpenRead($zip)
    # Exact count: Compress-Archive emits exactly one root entry per staged
    # file, so tolerating a missing entry would let a truncated archive pass.
    $ok = ($z.Entries.Count -ge $copied); $z.Dispose()
} catch { $ok = $false }

if (-not $ok) { Write-Host "[FAIL] zip verification failed: $zip" -ForegroundColor Red; exit 1 }

# Prune old snapshots beyond keepCount.
$all = @(Get-ChildItem $backupDir -Filter 'cc-setup-*.zip' | Sort-Object Name -Descending)
$pruned = 0
foreach ($old in ($all | Select-Object -Skip $keepCount)) { Remove-Item $old.FullName -Force -ErrorAction SilentlyContinue; $pruned++ }

Write-Host ("[ OK ] snapshot: {0} ({1} files, {2:N0} KB){3}" -f `
    (Split-Path $zip -Leaf), $copied, ((Get-Item $zip).Length / 1KB), $(if ($pruned) { ", pruned $pruned old" } else { "" })) -ForegroundColor Green
exit 0
