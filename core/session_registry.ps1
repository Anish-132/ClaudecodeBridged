<#
.SYNOPSIS
    Session Registry for multi-terminal Claude Code coordination.
    Tracks active sessions, lanes, heartbeats, and provides cross-session queries.

.DESCRIPTION
    This module is the backbone of the 4-terminal handshake protocol.
    Every claude-auto.ps1 launch registers here; background heartbeats keep entries fresh.
    Stale entries (>5min no heartbeat) are auto-cleaned.
    Designed to be dot-sourced by launchers and called directly for queries.

.EXAMPLE
    . "P:\ClaudeCode-Setup\core\session_registry.ps1"
    Register-Session -Lane "orchestrator" -Task "dashboard build" -Files @("cc-statusline.js")

.EXAMPLE
    Get-SessionRegistry | Format-Table Id, Lane, Task, HeartbeatAge

.NOTES
    Registry file: P:\ClaudeCode-Setup\core\.claude\sessions\registry.json
    Each entry: id, pid, lane, task, files[], start, lastHeartbeat, cwd, launcher, args
#>

$script:registryPath = Join-Path $PSScriptRoot '.claude\sessions\registry.json'
$script:heartbeatIntervalSec = 30
$script:staleThresholdSec = 300  # 5 minutes

function Initialize-Registry {
    $dir = Split-Path $script:registryPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not (Test-Path $script:registryPath)) {
        @() | ConvertTo-Json -Depth 3 | Set-Content $script:registryPath -Encoding utf8
    }
}

function Load-Registry {
    Initialize-Registry
    try {
        $content = Get-Content $script:registryPath -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($content)) { return @() }
        return $content | ConvertFrom-Json
    } catch {
        Write-Warning "Registry corrupt, resetting: $($_.Exception.Message)"
        @() | ConvertTo-Json -Depth 3 | Set-Content $script:registryPath -Encoding utf8
        return @()
    }
}

function Save-Registry($registry) {
    Initialize-Registry
    try {
        $registry | ConvertTo-Json -Depth 4 | Set-Content $script:registryPath -Encoding utf8 -ErrorAction Stop
    } catch {
        Write-Error "Failed to save registry: $($_.Exception.Message)"
    }
}

function Register-Session {
    param(
        [Parameter(Mandatory)][string]$Lane,
        [string]$Task = "",
        [string[]]$Files = @(),
        [string]$Launcher = "claude-auto.ps1",
        [string[]]$Args = @()
    )

    $registry = Load-Registry
    $sessionId = "cc-$PID-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    $now = (Get-Date).ToString("o")

    # Remove any existing entry for this PID (re-registration)
    $registry = @($registry | Where-Object { $_.pid -ne $PID })

    $entry = [ordered]@{
        id             = $sessionId
        pid            = $PID
        lane           = $Lane
        task           = $Task
        files          = $Files
        start          = $now
        lastHeartbeat  = $now
        cwd            = (Get-Location).Path
        launcher       = $Launcher
        args           = $Args -join ' '
        hostname       = $env:COMPUTERNAME
        user           = $env:USERNAME
    }

    $registry += $entry
    Save-Registry $registry

    # Start heartbeat background job
    $jobName = "SessionHeartbeat-$PID"
    if (Get-Job -Name $jobName -ErrorAction SilentlyContinue) {
        Get-Job -Name $jobName | Stop-Job | Remove-Job -Force
    }
    $scriptBlock = {
        param($regPath, $pid, $interval)
        while ($true) {
            Start-Sleep -Seconds $interval
            $reg = @()
            try { $reg = Get-Content $regPath -Raw | ConvertFrom-Json } catch { continue }
            $entry = $reg | Where-Object { $_.pid -eq $pid } | Select-Object -First 1
            if (-not $entry) { break }  # session unregistered, stop heartbeat
            $entry.lastHeartbeat = (Get-Date).ToString("o")
            $reg | ConvertTo-Json -Depth 4 | Set-Content $regPath -Encoding utf8
        }
    }
    Start-Job -Name $jobName -ScriptBlock $scriptBlock -ArgumentList $script:registryPath, $PID, $script:heartbeatIntervalSec | Out-Null

    Write-Host "[Registry] Registered: $sessionId (lane: $Lane, pid: $PID)" -ForegroundColor Cyan
    return $sessionId
}

function Unregister-Session {
    param([int]$ProcessId = 0)

    if ($ProcessId -eq 0) { $ProcessId = $PID }
    $registry = Load-Registry
    $entry = $registry | Where-Object { $_.pid -eq $ProcessId } | Select-Object -First 1
    if ($entry) {
        $registry = @($registry | Where-Object { $_.pid -ne $ProcessId })
        Save-Registry $registry
        Write-Host "[Registry] Unregistered: $($entry.id) (lane: $($entry.lane))" -ForegroundColor DarkGray
    }

    # Stop heartbeat job
    $jobName = "SessionHeartbeat-$ProcessId"
    if (Get-Job -Name $jobName -ErrorAction SilentlyContinue) {
        Get-Job -Name $jobName | Stop-Job | Remove-Job -Force
    }
}

function Heartbeat-Session {
    param([int]$ProcessId = 0)

    if ($ProcessId -eq 0) { $ProcessId = $PID }
    $registry = Load-Registry
    $entry = $registry | Where-Object { $_.pid -eq $ProcessId } | Select-Object -First 1
    if ($entry) {
        $entry.lastHeartbeat = (Get-Date).ToString("o")
        Save-Registry $registry
    }
}

function Get-SessionRegistry {
    param(
        [switch]$CleanStale,
        [switch]$OnlyActive
    )

    $registry = Load-Registry
    $now = Get-Date

    if ($CleanStale -or $OnlyActive) {
        $registry = @($registry | Where-Object {
            try {
                $hb = [DateTimeOffset]::Parse($_.lastHeartbeat)
                $age = ($now - $hb).TotalSeconds
                return $age -le $script:staleThresholdSec
            } catch { return $false }
        })
        if ($CleanStale) { Save-Registry $registry }
    }

    return $registry
}

function Get-SessionByLane {
    param([string]$Lane)
    $registry = Get-SessionRegistry -OnlyActive
    return @($registry | Where-Object { $_.lane -eq $Lane })
}

function Get-SessionByPID {
    param([int]$ProcessId = 0)

    if ($ProcessId -eq 0) { $ProcessId = $PID }
    $registry = Load-Registry
    return $registry | Where-Object { $_.pid -eq $ProcessId } | Select-Object -First 1
}

function Set-SessionTask {
    param([string]$Task, [string[]]$Files = @(), [int]$ProcessId = 0)
    if ($ProcessId -eq 0) { $ProcessId = $PID }
    $registry = Load-Registry
    $entry = $registry | Where-Object { $_.pid -eq $ProcessId } | Select-Object -First 1
    if ($entry) {
        $entry.task = $Task
        if ($Files.Count -gt 0) { $entry.files = $Files }
        $entry.lastHeartbeat = (Get-Date).ToString("o")
        Save-Registry $registry
    }
}

function Test-LaneConflict {
    param([string]$Lane, [string]$ExcludePID = "")
    $sessions = Get-SessionRegistry -OnlyActive
    $conflict = $sessions | Where-Object { $_.lane -eq $Lane -and $_.pid -ne $ExcludePID }
    return $conflict.Count -gt 0
}

function Get-LaneSuggestion {
    param([string]$PreferredLane)
    $lanes = @("orchestrator", "ytshorts", "routing", "tooling", "research", "debug")
    if (-not (Test-LaneConflict $PreferredLane)) { return $PreferredLane }
    foreach ($l in $lanes) {
        if (-not (Test-LaneConflict $l)) { return $l }
    }
    return "$PreferredLane-$PID"  # fallback: unique-ify
}

function Send-LaneMessage {
    param(
        [Parameter(Mandatory)][string]$TargetLane,
        [Parameter(Mandatory)][string]$Message,
        [string]$Type = "info"  # info, warning, handoff, query
    )
    $targets = Get-SessionByLane $TargetLane
    foreach ($t in $targets) {
        $msg = @{
            fromLane = (Get-SessionByPID $PID).lane
            fromPid  = $PID
            type     = $Type
            text     = $Message
            ts       = (Get-Date).ToString("o")
        } | ConvertTo-Json -Compress
        # Use SendMessage tool via shell (cross-session)
        $encoded = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($msg))
        # This would be invoked by the Claude session, not directly here
        Write-Host "[Registry] Would send to lane '$TargetLane' (pid $($t.pid)): $Message" -ForegroundColor DarkGray
    }
}

function Show-RegistryStatus {
    $reg = Get-SessionRegistry -CleanStale
    if (-not $reg.Count) {
        Write-Host "[Registry] No active sessions" -ForegroundColor Yellow
        return
    }
    Write-Host "`n== SESSION REGISTRY ==" -ForegroundColor Cyan
    foreach ($s in $reg) {
        $age = [math]::Round(((Get-Date) - [DateTimeOffset]::Parse($s.lastHeartbeat)).TotalSeconds)
        $status = if ($age -le 60) { "ACTIVE" } elseif ($age -le 300) { "IDLE" } else { "STALE" }
        $color = switch ($status) { "ACTIVE" { "Green" } "IDLE" { "Yellow" } default { "Red" } }
        Write-Host ("  [{0}] {1,-14} pid={2,-6} lane={3,-12} age={4,3}s  {5}" -f $status, $s.id, $s.pid, $s.lane, $age, $s.task) -ForegroundColor $color
    }
    Write-Host ""
}

# (disabled: file is dot-sourced, not imported) Export-ModuleMember -Function Register-Session, Unregister-Session, Heartbeat-Session, Get-SessionRegistry, Get-SessionByLane, Get-SessionByPID, Set-SessionTask, Test-LaneConflict, Get-LaneSuggestion, Send-LaneMessage, Show-RegistryStatus