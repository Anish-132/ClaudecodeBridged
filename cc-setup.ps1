# cc-setup.ps1 - first-run screen (console version). Paste ONE key, see a green tick, start Claude Code.
# Windows PowerShell 5.1, ASCII only. Keys are stored encrypted for your Windows user only.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\keystore.ps1"

Clear-Host
Write-Host 'ClaudeBridged - run Claude Code on free models' -ForegroundColor Cyan
Write-Host ''
Write-Host '  * Unofficial community project. Not made or endorsed by Anthropic.'
Write-Host '  * Free models are weaker than Claude and have rate limits.'
Write-Host '  * Replies can take a few seconds to half a minute.'
Write-Host '  * Your key is stored encrypted for your Windows user only.'
Write-Host ''

$order = @('nvidia','openrouter')
$again = $true
while ($again) {
  for ($i = 0; $i -lt $order.Count; $i++) {
    $pn = $order[$i]
    "  [{0}] {1}  ({2} key(s) saved)" -f ($i + 1), $script:Providers[$pn].name, @(Read-KeyStore $pn).Count
  }
  $sel = Read-Host 'Which provider is your key for? (number, Enter to skip)'
  if (-not $sel) { break }
  if ($sel -notmatch '^\d+$' -or [int]$sel -lt 1 -or [int]$sel -gt $order.Count) { Write-Host 'Pick a number from the list.'; continue }
  $prov = $order[[int]$sel - 1]
  $pv = $script:Providers[$prov]

  $open = Read-Host "Open the $($pv.name) key page in your browser? (Y/n)"
  if ($open -notmatch '^[nN]') { Start-Process $pv.url }

  $sec = Read-Host 'Paste your key here (it stays hidden)' -AsSecureString
  $plain = ConvertTo-Plain $sec
  if (-not $plain.Trim()) { Write-Host 'Nothing pasted.' -ForegroundColor Yellow; continue }
  if (-not $plain.StartsWith($pv.prefix)) { Write-Warning "This key does not start with '$($pv.prefix)'. Make sure you copied all of it." }

  Write-Host 'Testing your key with a real request ...'
  $r = Test-ProviderKey $prov $plain
  if (-not $r.Ok -and $r.Code -eq 0) { Start-Sleep 3; $r = Test-ProviderKey $prov $plain }
  if ($r.Ok) {
    $label = 'key' + (1 + @(Read-KeyStore $prov).Count)
    Save-Key $prov $label $sec
    Write-Host "[ OK ] $($r.Msg). Saved." -ForegroundColor Green
    if (@(Read-KeyStore $prov).Count -gt 1) { Write-Host 'Note: free quotas are often per account, so extra keys may not add capacity.' }
  } else {
    Write-Host "[FAIL] $($r.Msg)" -ForegroundColor Red
    Write-Host 'The key was not saved. Check it and try again.'
  }
  $a = Read-Host 'Add another key? (y/N)'
  $again = ($a -match '^[yY]')
}

$total = 0
foreach ($pn in $order) { $total += @(Read-KeyStore $pn).Count }
if ($total -eq 0) { Write-Host 'No keys saved yet. Run this again when you have one.'; return }
$go = Read-Host 'Start Claude Code now? (Y/n)'
if ($go -notmatch '^[nN]') { & "$PSScriptRoot\cc-run.ps1" }
