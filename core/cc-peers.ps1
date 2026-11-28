# cc-peers.ps1
# File-based peer discovery fallback for when ListAgents doesn't see cross-terminal sessions.
# Reads .claude/sessions/*.json written by claude-auto.ps1 and cc-local.ps1 on startup.
# Usage: .\cc-peers.ps1 [-Cwd <path>] [-StaleSec <seconds>]

param(
    [string]$Cwd = (Split-Path $PSScriptRoot),
    [int]$StaleSec = 3600
)

$sessionRegistryDir = Join-Path $Cwd '.claude\sessions'
$now = Get-Date

if (-not (Test-Path $sessionRegistryDir)) {
    Write-Host "== CC-PEERS: no session registry at $sessionRegistryDir ==" -ForegroundColor Yellow
    Write-Host "Start a session with .\claude-auto.ps1 or .\cc-local.ps1 to create entries." -ForegroundColor DarkGray
    exit 0
}

$files = Get-ChildItem -Path $sessionRegistryDir -Filter '*.json' -ErrorAction SilentlyContinue
if (-not $files.Count) {
    Write-Host "== CC-PEERS: registry exists but empty ==" -ForegroundColor Yellow
    exit 0
}

Write-Host "`n== CC-PEERS: discovered sessions ==" -ForegroundColor Cyan
Write-Host ("  {0,-36} {1,6} {2,20} {3,-12} {4}" -f "ID", "PID", "STARTED", "LAUNCHER", "ARGS") -ForegroundColor DarkGray

$active = 0
foreach ($f in $files) {
    try {
        $s = Get-Content $f.FullName -Raw | ConvertFrom-Json
        $age = ($now - [datetime]$s.start).TotalSeconds
        $stale = $age -gt $StaleSec
        $color = if ($stale) { "DarkGray" } else { "Green" }
        $active++

        $startStr = ([datetime]$s.start).ToString("MM-dd HH:mm:ss")
        $argsStr = if ($s.args) { $s.args } else { "" }
        Write-Host ("  {0,-36} {1,6} {2,20} {3,-12} {4}" -f $s.id, $s.pid, $startStr, $s.launcher, $argsStr) -ForegroundColor $color
        if ($stale) { Write-Host "       (stale > $([int]($StaleSec/60))m - process likely exited without cleanup)" -ForegroundColor DarkGray }
    } catch {
        Write-Host ("  {0} (unreadable: {1})" -f $f.Name, $_.Exception.GetType().Name) -ForegroundColor Red
    }
}

Write-Host "`nActive (non-stale): $active / $($files.Count)`n" -ForegroundColor $(if ($active -gt 0) { "Green" } else { "Yellow" })