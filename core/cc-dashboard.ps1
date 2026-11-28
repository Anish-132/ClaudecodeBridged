<#
.SYNOPSIS
    Launcher for the live interactive dashboard (cc-dashboard.js).

.DESCRIPTION
    Starts the Node.js dashboard server on http://127.0.0.1:8765
    and optionally opens it in the default browser.

.PARAMETER Port
    Port to run the dashboard on (default 8765).

.PARAMETER NoBrowser
    Don't open the browser automatically.

.PARAMETER Background
    Run in background as a PowerShell job (returns job object).

.EXAMPLE
    .\cc-dashboard.ps1
    # Starts dashboard and opens browser

.EXAMPLE
    .\cc-dashboard.ps1 -Background
    # Starts as background job, use Get-Job to manage

.NOTES
    Requires Node.js on PATH. Dashboard files in P:\ClaudeCode-Setup\core\dashboard\
#>

param(
    [int]$Port = 8765,
    [switch]$NoBrowser,
    [switch]$Background
)

$scriptPath = Join-Path $PSScriptRoot 'cc-dashboard.js'
$dashboardDir = Join-Path $PSScriptRoot 'dashboard'

if (-not (Test-Path $scriptPath)) {
    Write-Error "Dashboard server not found at $scriptPath"
    exit 1
}
if (-not (Test-Path $dashboardDir)) {
    Write-Error "Dashboard directory not found at $dashboardDir"
    exit 1
}

if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    Write-Error "Node.js not found on PATH. Install Node.js to run the dashboard."
    exit 1
}

# Check if port is already in use
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
try {
    $listener.Start()
    $listener.Stop()
} catch {
    Write-Warning "Port $Port already in use. Dashboard may already be running."
    if (-not $NoBrowser) {
        Start-Process "http://127.0.0.1:$Port"
    }
    exit 0
}

# Kill any stale dashboard node processes still holding the port from an
# earlier manual start (EADDRINUSE crash loop otherwise). Only matches the
# exact script name so unrelated node processes are untouched.
Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'cc-dashboard\.js' } |
    ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch {} }

Write-Host "[Dashboard] Starting on http://127.0.0.1:$Port" -ForegroundColor Cyan

if ($Background) {
    $job = Start-Job -ScriptBlock {
        param($scriptPath, $port)
        & node $scriptPath
    } -ArgumentList $scriptPath, $Port -Name "CC-Dashboard"
    Write-Host "[Dashboard] Started as background job: $($job.Name) (ID: $($job.Id))" -ForegroundColor Green
    Write-Host "  Manage with: Get-Job -Name 'CC-Dashboard' | Stop-Job" -ForegroundColor DarkGray

    # Give it a moment to start
    Start-Sleep -Seconds 2
    if (-not $NoBrowser) {
        Start-Process "http://127.0.0.1:$Port"
    }
    $job
} else {
    # Foreground - blocks until Ctrl+C
    if (-not $NoBrowser) {
        Start-Sleep -Seconds 1
        Start-Process "http://127.0.0.1:$Port"
    }
    Write-Host "[Dashboard] Press Ctrl+C to stop" -ForegroundColor DarkGray
    & node $scriptPath
}